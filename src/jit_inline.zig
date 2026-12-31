//! A bounded, feedback-driven SSA region rooted at a JS call. JS register
//! moves rename values. A nested body consumes its caller's value IDs and
//! returns a value ID, so facts and load forwarding cross call boundaries.
//! Unsupported regions leave the existing call lowering untouched.
const std = @import("std");
const bc = @import("bytecode.zig");
const shapes = @import("shapes.zig");
const paths = @import("access_path.zig");
const live = @import("jit_inline_live.zig");
const LocalFacts = @import("jit_locals.zig");
const recovery = @import("jit_resume.zig");
const construction = @import("jit_construct.zig");
const arrays = @import("jit_new_array.zig");
const numeric = @import("jit_loop.zig");
const math_forward = @import("jit_math_forward.zig");
const V = bc.Value;
pub const Id = recovery.Id;
const Index = bc.Index;
const Allocator = std.mem.Allocator;
const Error = error{ OutOfMemory, Unsupported };
pub const registers = 12;
const max_nodes = 832;
// A hot entry with several dispatch arms before a trained backedge
// may contain a second dispatch tree in the body. Reserve this larger
// budget once, at the loop header. Value and spill limits stay fixed.
const loop_nodes = 1280;
const loop_work = 3328;
const loop_alternates = 28;
pub const max_values = 768;
const max_slots = 256;
const max_work = 800;
const max_depth = 6;
const trained_work = 1024;
// Constructor projections and intrinsics cannot suspend. Charge their
// logical stack depth to the entry guard separately from the number of
// frames recovery can actually rebuild. Allow two forwarding chains.
const max_logical_depth = max_depth + 6;
// A dispatch can admit several methods. Keep the limit per region finite
// even when multiple nested sites share the same targets.
const dispatch_work = 2048;
// Charge each extra target and its merge edge. Twelve binary calls or
// four four-way sites still share the same node and work budgets.
const max_alternates = 12;
const none = std.math.maxInt(Id);
const undef: Id = 0;

pub const Kind = enum { unknown, number, object, boolean, string, empty };

pub const Shapes = struct {
    ids: [bc.PropertyCache.ways]u32 = @splat(0),
    n: u8 = 0,

    fn permits(s: Shapes, shape: u32) bool {
        return std.mem.findScalar(u32, s.ids[0..s.n], shape) != null;
    }

    fn covers(s: Shapes, prior: Shapes) bool {
        if (prior.n == 0) return false;
        for (prior.ids[0..prior.n]) |shape| if (!s.permits(shape)) return false;
        return true;
    }
};

pub const Field = struct {
    pub const Barrier = enum { none, maybe, reference };

    key: []const u8,
    entry: bc.PropertyEntry,
    alternatives: []const bc.PropertyEntry = &.{},
    inherited: ?*const Property = null,
    shapes: Shapes,
    check_shape: bool = true,
    check_object: bool = true,
    barrier: Barrier = .none,
    check_backing: bool = false,

    /// A pinned address is sufficient once object and shape checks
    /// dominate the access and no GC barrier is needed.
    pub fn directSlot(p: *const Field) bool {
        return !p.check_object and !p.check_shape and p.barrier == .none and
            p.inherited == null and p.alternatives.len == 0 and
            p.entry.shape != shapes.array;
    }
};

pub const ReadArm = union(enum) {
    absent,
    field: *const Field,
    property: *const Property,

    // The backends test common receiver facts once before dispatch.
    fn sharedChecks(arm: ReadArm) u16 {
        return switch (arm) {
            .absent => 0,
            .property => |p| @as(u16, @intCast(p.alternatives.len -| 1)) *
                (@as(u16, @intFromBool(p.check_object)) + @intFromBool(p.check_realm) + @intFromBool(p.singleLinkSet())),
            .field => |p| @as(u16, if (p.check_object) @intCast(p.alternatives.len -| 1) else 0) +
                if (p.inherited) |alt| (ReadArm{ .property = alt }).sharedChecks() else 0,
        };
    }
};

/// The same source-level property may see a primitive and an object.
/// Keep their success paths distinct so a mixed read proves no object
/// shape, prototype path or receiver kind for later uses.
pub const Primitive = struct {
    key: []const u8,
    cache: bc.PrimitiveCache,
    object: ReadArm,
    check: bool,

    pub fn expected(kind: bc.PrimitiveCache.Type) bc.RuntimeType {
        return switch (kind) {
            .length, .string => .string,
            .number => .number,
            .boolean => .boolean,
            .symbol => .symbol,
            .bigint => .bigint,
            .unseen => unreachable,
        };
    }

    fn inferred(kind: bc.PrimitiveCache.Type) Kind {
        return switch (kind) {
            .length, .string => .string,
            .number => .number,
            .boolean => .boolean,
            else => .unknown,
        };
    }
};

pub const WideRead = struct {
    key: []const u8,
    object: ReadArm,
    primitive: ?*const Primitive,
};

pub const Property = struct {
    key: []const u8,
    path: paths.Path,
    alternatives: []const paths.Path = &.{},
    shapes: Shapes,
    validated: bool,
    shape_dispatch: bool = false,
    check_shape: bool = true,
    check_realm: bool = true,
    check_object: bool,

    /// Ordinary descriptor storage and direct field slots are disjoint.
    /// A store to a compact field of the same name cannot update the
    /// inherited value. Structural writes and indexed effects still
    /// require a fresh lookup. Every possible holder must qualify.
    fn stable(p: *const Property, writes: Effects, body: []const Step) bool {
        if (!writes.affectsLoop(body, p.key)) return true;
        if (writes.layout or writes.descriptors or writes.affectsIndex(p.key) or !p.path.descriptor) return false;
        for (p.alternatives) |path| if (!path.descriptor) return false;
        return true;
    }

    /// A hit on the immediately enclosing method fixes either this
    /// receiver or its layout and first prototype revision. With no
    /// structural writes, the first successful lookup proves the rest
    /// of this path for the duration of the loop.
    pub fn repeatedMethod(p: *const Property, loop: *const Loop) bool {
        const layout = p.path.layout orelse return false;
        return !layout.external and p.path.depth > 0 and p.path.address != 0 and
            p.alternatives.len == 0 and !loop.effects.layout and !loop.effects.affects(p.key);
    }

    /// A shape and a single live prototype revision distinguish these
    /// arms without chasing the same prototype for every alternative.
    /// Dictionaries, external layouts and longer paths keep their own
    /// descriptor and full chain validation.
    pub fn singleLinkSet(p: *const Property) bool {
        if (p.alternatives.len < 2 or p.validated or p.shape_dispatch or !p.check_shape) return false;
        for (p.alternatives) |path| {
            const layout = path.layout orelse return false;
            if (layout.external or path.depth != 1 or path.links[0] == 0) return false;
        }
        return true;
    }
};

/// One forward edge between acyclic bytecode blocks. The branch patch
/// lives on the edge until the destination emits its parallel copies.
pub const Edge = struct {
    next: ?*Edge,
    slots: []const Id,
    cursor: Id,
    branch: ?u32 = null,
    // A fused receiver guard can also enter this edge via a cold
    // nullish check. Record the start of the edge's parallel copies.
    primitive: ?struct { at: u32, target: ?u32 = null } = null,
    predicate: Id = undef,
    // A short-circuit edge can share a later branch destination.
    redirected: ?*Edge = null,
    condition: enum { always, yes, no } = .always,
    // Filled after scheduling. A fallthrough without an explicit edge
    // has no jump, so its inputs stay live until the join itself.
    jump_end: Id = 0,
    // An explicit unconditional predecessor can write the parallel
    // copies before its jump. Zero retains the usual merge block.
    copy_at: Id = 0,
    // A fused bit test can leave its converted input in the integer
    // result register on both successors. Only lowering fills this in.
    word_input: Id = undef,
};

// Writes on any incoming path since the common dominator. Properties
// are tracked by name, never by receiver, because two SSA values may
// denote the same object. A name collision only prevents forwarding.
// Dense stores preserve the bounds of already existing elements. A
// resize can kill both a value and its bounds. All typed views may alias.
const Effects = struct {
    keys: u64 = 0,
    descriptors: bool = false,
    layout: bool = false,
    elements: bool = false,
    resize: bool = false,
    views: bool = false,
    captures: bool = false,

    fn keyBit(key: []const u8) u64 {
        return @as(u64, 1) << @truncate(std.hash.Wyhash.hash(0, key));
    }

    fn affects(w: Effects, key: []const u8) bool {
        if (w.keys != 0 and w.keys & keyBit(key) != 0) return true;
        return w.affectsIndex(key);
    }

    // A complete loop includes the stores in every nested branch.
    // Resolve key hash collisions and keep an exact receiver only if
    // every matching write is a direct store to the same SSA value.
    const Writer = union(enum) { absent, receiver: Id, unknown };

    fn writerFor(w: Effects, body: []const Step, key: []const u8) Writer {
        if (w.affectsIndex(key)) return .unknown;
        if (w.keys == 0 or w.keys & keyBit(key) == 0) return .absent;
        var receiver: Id = undef;
        for (body) |s| switch (s.op) {
            .put_keyed => return .unknown,
            .store_global => |slot| if (std.mem.eql(u8, slot.name, key)) return .unknown,
            .store => |p| if (std.mem.eql(u8, p.key, key)) {
                if (receiver != undef and receiver != s.x) return .unknown;
                receiver = s.x;
            },
            .descriptor_store => |t| if (std.mem.eql(u8, t.key.bytes(), key)) return .unknown,
            .transition => |t| if (t.key.is(V.empty) or std.mem.eql(u8, t.key.bytes(), key)) return .unknown,
            else => {},
        };
        return if (receiver == undef) .absent else .{ .receiver = receiver };
    }

    fn affectsLoop(w: Effects, body: []const Step, key: []const u8) bool {
        return w.writerFor(body, key) != .absent;
    }

    /// A layout change on an object allocated inside this loop cannot
    /// affect a receiver held on entry, or reached through a chain of
    /// stable preheader loads. Keep all layout effects for other bases.
    fn transitionsAreLocal(body: []const Step) bool {
        var created = std.StaticBitSet(max_values).empty;
        for (body) |part| switch (part.op) {
            .construct => created.set(part.result),
            .transition => if (!created.isSet(part.x)) return false,
            else => {},
        };
        return true;
    }

    fn affectsIndex(w: Effects, key: []const u8) bool {
        if (w.resize and std.mem.eql(u8, key, "length")) return true;
        return (w.elements or w.views) and @import("objects.zig").arrayIndex(key) != null;
    }

    fn combine(w: *Effects, other: Effects) void {
        w.keys |= other.keys;
        w.descriptors = w.descriptors or other.descriptors;
        w.layout = w.layout or other.layout;
        w.elements = w.elements or other.elements;
        w.resize = w.resize or other.resize;
        w.views = w.views or other.views;
        w.captures = w.captures or other.captures;
    }

    // The physical range contains every nested branch and loop. Skip
    // summaries here so a join built before a backedge was known cannot
    // make a now complete loop look like a write to every property.
    fn range(body: []const Step) Effects {
        var w = Effects{};
        for (body) |*part| switch (part.op) {
            .join, .header => {},
            else => w.include(part),
        };
        return w;
    }

    fn include(w: *Effects, s: *const Step) void {
        switch (s.op) {
            .store => |p| w.keys |= keyBit(p.key),
            .put_keyed => |p| {
                // A runtime string may name any own field. The weak
                // cache only permits overwriting an existing data slot.
                w.keys = std.math.maxInt(u64);
                w.descriptors = w.descriptors or p.dictionary;
            },
            .descriptor_store => |t| {
                w.keys |= keyBit(t.key.bytes());
                w.descriptors = true;
            },
            .store_global => |slot| {
                // A global slot can be a property of the global object.
                // Account for aliases both through globalThis and through
                // a prototype chain, even for a lexical shadow.
                w.keys |= keyBit(slot.name);
                w.descriptors = true;
            },
            .store_capture => w.captures = true,
            .transition => |t| {
                w.keys |= if (t.key.is(V.empty)) std.math.maxInt(u64) else keyBit(t.key.bytes());
                w.layout = true;
            },
            .put_element => w.elements = true,
            .array_method => |method| if (method.mutates()) {
                // Even a length-preserving move can copy a hole into
                // a previously present index through an alias.
                w.elements = true;
                w.resize = true;
            },
            .resize => {
                w.elements = true;
                w.resize = true;
            },
            .view => |v| w.views = w.views or v.write,
            .join => |j| w.combine(j.effects),
            .header => |h| if (h.closed) w.combine(h.effects) else {
                w.* = .{ .keys = std.math.maxInt(u64), .layout = true, .elements = true, .resize = true, .views = true, .captures = true };
            },
            else => {},
        }
    }
};

pub const Join = struct {
    edges: *Edge,
    first: Id,
    effects: Effects = .{},
    // A zero here means the incoming IDs agree. Each non-zero result is
    // a phi defined on entry to this block, after all incoming uses.
    results: []Id,
};

pub const Test = enum { truthy, nullish, loosely_null, nil, undef };

/// A natural loop has one preheader, one backward edge and any number of
/// forward exits. Only values both written and live at the header need phis.
pub const Loop = struct {
    head: Index,
    tail: Index,
    phi: []Carry,
    start: Id = none,
    end: Id = none,
    entry: *const recovery.State = undefined,
    incoming: Id = 0,
    label: u32 = 0,
    closed: bool = false,
    advance_backing: bool = false,
    // A named store with transition feedback can change the shape of
    // a pre-existing receiver on a previous trip. Treat that as a
    // layout barrier until we have the complete loop effect summary.
    may_transition: bool = false,
    check_detectable: bool = false,
    effects: Effects = .{},

    fn affects(h: *const Loop, steps: []const Step, key: []const u8) bool {
        return !h.closed or h.effects.affectsLoop(steps[h.start + 1 .. h.end], key);
    }

    const Carry = struct { reg: u8, input: Id, result: Id, next: Id = undef };

    fn find(a: Allocator, f: *const Frame, tail: Index) Error!?*Loop {
        if (tail == bc.none) return null;
        // An optimized callee can already have a register loop, a
        // closed-form reduction or another whole-loop specialization.
        // Peak backedges bound the trips of either loop in a frame.
        // Keep short loops available when a handful of trips cannot
        // amortize a separate call.
        if (f.code.optimized) |image| {
            if (image.register_loops != 0 and (!f.code.hasFeedback() or f.code.peak_backedges >= 8)) return error.Unsupported;
        }
        const insts = f.code.insts;
        const head = insts[tail].a;
        // A region plan validates whole ranges and can specialize for
        // multiple element kinds, keep unboxed reductions or use SIMD.
        // A scalar inline would repeat its checks on every trip.
        if (numeric.Plan.analyze(f.code, tail)) |plan| {
            if (plan.num_regions != 0) return error.Unsupported;
        }
        // A counted state kernel accumulates machine integers and guards
        // its fixed buffer once. Keep it instead of doing per-iteration
        // view checks and conversions in the tagged loop.
        for (insts[head..tail]) |ins| {
            if ((ins.op == .get or ins.op == .set) and ins.indexed != .dense) {
                if (@import("jit_state.zig").Plan.analyze(f.code, tail) != null) return error.Unsupported;
                break;
            }
        }
        for (insts[0..head]) |ins| {
            const dest = switch (ins.op) {
                .if_true, .if_false, .if_defined, .if_nullish, .if_not_nullish => ins.b,
                .jump => ins.a,
                else => continue,
            };
            if (dest > head and dest <= tail) return error.Unsupported;
        }
        var written: live.Mask = 0;
        var may_transition = false;
        for (insts[head..tail]) |ins| switch (ins.op) {
            .jump, .if_true, .if_false, .if_nullish, .if_not_nullish, .if_defined, .clone_local, .write_up, .write_global, .throw, .ret => {},
            .set => may_transition = may_transition or ins.hasTransition(),
            .next => written |= live.bit(ins.a) | live.bit(ins.c),
            .read_local, .move, .write_local => if (ins.a != ins.b) {
                written |= live.bit(ins.a);
            },
            else => written |= live.bit(ins.a),
        };
        var mask = written & f.needed.get(head);
        const phi = try a.alloc(Carry, @popCount(mask));
        for (phi) |*c| {
            c.* = .{ .reg = @intCast(@ctz(mask)), .input = undef, .result = undef };
            mask &= mask - 1;
        }
        const loop = try a.create(Loop);
        loop.* = .{ .head = head, .tail = tail, .phi = phi, .may_transition = may_transition };
        return loop;
    }
};

pub const Alternate = struct {
    misses: std.ArrayList(u32) = .empty,
};

pub const Allocation = struct {
    program: construction.Destination,
    // When present, validate the constructor without creating a receiver.
    // Nonzero guards a data slot on the immediate prototype as well.
    prototype_guard: ?u32 = null,
    // Reserved by loop scheduling. An escaping object still needs its
    // allocation in the body. Only a virtual check may move here.
    check_at: Id = none,
    discard: ?*@import("jit_discard.zig").Discard = null,
    prior_is_prototype: bool = false,
    fields: []const Id,
    parents: std.ArrayList(Parent) = .empty,
    literal: ?*const Literal = null,
    const Literal = struct { code: *bc.Code, pc: Index, inputs: []const Id, fields: numeric.FieldMask };

    const Parent = struct { program: construction.Program, callee: Id, fields: []const Id, child_index: u8 };

    pub fn prechecked(alloc: *const Allocation) bool {
        return alloc.check_at != none and alloc.prototype_guard != null;
    }

    pub fn reusePrototype(alloc: *const Allocation) bool {
        return alloc.prior_is_prototype and alloc.prototype_guard == 0;
    }

    /// The constructor's verified own slots contain these values until a possible
    /// alias writes them. In a composed allocation the result is the
    /// outermost parent, whose child is private to the allocation helper.
    fn initialField(alloc: *const Allocation, key: []const u8) ?Id {
        if (alloc.parents.items.len != 0 or alloc.program != .instance) return null;
        const p = &alloc.program.instance;
        var i: usize = p.count;
        while (i != 0) {
            i -= 1;
            if (!std.mem.eql(u8, key, p.names[i])) continue;
            // The child is published by the commit helper. Obtain that
            // object from the live field, never its placeholder input.
            if (alloc.literal) |lit| if (lit.fields & (@as(numeric.FieldMask, 1) << @intCast(i)) != 0) return null;
            return alloc.fields[i];
        }
        return null;
    }
};

pub const View = struct {
    kind: bc.Indexed,
    write: bool,
    check_object: bool,
    check_kind: bool = true,
    check_mutable: bool,
};

const Dense = struct {
    check_object: bool,
    // Zero needs a dynamic bounds check. A fixed index or a masked
    // integer may instead give a small compile-time upper bound.
    minimum: u16,
};

const KeyAccess = struct {
    absence: ?*const recovery.Retry.Absence = null,
    check_object: bool,
    dictionary: bool,
    // A subsequent computed addition uses this key. Keep a cache miss local.
    refill: bool = false,
    check_barrier: bool = false,
};

const ArrayMethod = struct {
    kind: bc.Intrinsic,
    arguments: []const Id,

    fn mutates(method: ArrayMethod) bool {
        return switch (method.kind) {
            .array_shift, .array_unshift, .array_splice, .array_reverse, .array_fill, .array_copyWithin => true,
            else => false,
        };
    }
};

pub const Step = struct {
    op: union(enum) {
        target: *bc.Code,
        alternate: *Alternate,
        object,
        same_receiver,
        number,
        string,
        field: *const Field,
        primitive: *const Primitive,
        wide: *const WideRead,
        store: *const Field,
        descriptor_store: struct { key: V, hint: u32 },
        // V.empty denotes a computed addition. Its key is the live SSA
        // operand z and may alias every named access.
        transition: struct { cache: *const paths.Cache, key: V, check: @import("jit_transition.zig").Check, own: ?*const Field },
        property: *const Property,
        prototype,
        keyed: KeyAccess,
        put_keyed: KeyAccess,
        dense_guard: u16,
        element: Dense,
        put_element: Dense,
        resize: enum { push, pop, pop_pushed },
        view: View,
        metadata: bc.Feedback,
        global: struct { cache: *bc.GlobalCache, name: []const u8, expected: ?u64 = null },
        captured: Index,
        bound_argument: Index,
        argument_index: u8,
        store_capture: Index,
        store_global: recovery.GlobalWrite,
        lexical: enum { receiver, target },
        arithmetic: bc.Op,
        concat: @import("jit_string_add.zig").Inline.Kind,
        join_read: @import("jit_join_read.zig").Program,
        word_test: bc.Op,
        numeric_call: usize,
        dense_sum: *const @import("jit_dense_sum.zig"),
        reduction: *const @import("jit_series.zig").Reduction,
        memo: struct { code: *const bc.Code, depth: u8 },
        membership,
        builtin_op: bc.Intrinsic,
        replace_literal: @import("regexp.zig").LiteralReplace,
        array_method: ArrayMethod,
        select,
        number_select,
        literal_select: V,
        number_truth,
        construct: *Allocation,
        new_literal: []const Id,
        enumeration: enum { start, next },
        copy_record: enum { spread, assign },
        projected_return,
        tail_transfer,
        forwarded_call,
        math_forward,
        math_invocation,
        protector: @import("protectors.zig").Guard,
        verified_call,
        verified_constructor: bool,
        elided,
        header: *Loop,
        back: *Loop,
        copy,
        edge: *Edge,
        join: *Join,
        compare: bc.Op,
        identity,
        strict,
        checked_eq: usize,
        type_is: bc.RuntimeType,
        typeof,
        reference,
        builtin: u32,
        math: @import("math_ops.zig").Operation,
        test_value: Test,
        receiver_test: struct { loose: bool, realm: bool },
        tail_invoke,
        exit,
    },
    x: Id = undef,
    y: Id = undef,
    z: Id = undef,
    checked: bool = false,
    // An integral key is independent of a particular backing length.
    integral_key: bool = false,
    // Dense bounds do not establish that a different slot is nonempty.
    present: bool = false,
    prepared: bool = false,
    // Set by lowering only. A tagged field can move straight between
    // its memory slot and this allocated register.
    field_register: ?u8 = null,
    capture_slots: bool = false,
    array_proven: bool = false,
    // A guard and its covered reads share one pinned array backing.
    // Scheduling selects the pair. Lowering assigns its stack offset.
    backing: ?u16 = null,
    at_cursor: bool = false,
    mask_exponent: u16 = 0,
    // Lowering has the low word of x in the integer result register.
    // The regular source remains available for recovery.
    word_input: bool = false,
    insertion: ?*Alternate = null,
    branch: ?*Edge = null,
    alternate: ?*Alternate = null,
    result: Id = undef,
    // The absence of a state means an entry check can still use the
    // ordinary call with the already evaluated operands.
    before: ?*const recovery.State = null,
    prev: Id = none,
    invert: bool = false,
    live_regs: u16 = 0,

    // These values are read by a helper in addition to x, y and z.
    pub fn keepInputs(s: *const Step, last: []Id, end: Id) void {
        if (s.op == .array_method) {
            for (s.op.array_method.arguments) |arg| last[arg] = end;
        }
        if (s.op == .new_literal) {
            for (s.op.new_literal) |field| last[field] = end;
        }
        if (s.op == .construct) {
            for (s.op.construct.fields) |field| last[field] = end;
            if (s.op.construct.literal) |lit| for (lit.inputs) |id| {
                last[id] = end;
            };
            for (s.op.construct.parents.items) |parent| {
                last[parent.callee] = end;
                for (parent.fields) |field| last[field] = end;
            }
        }
    }

    pub fn directEnumeration(s: *const Step) bool {
        return s.op == .enumeration and s.op.enumeration == .next and s.y != undef;
    }

    pub fn enumeratedRead(s: *const Step) bool {
        return s.op == .keyed and s.z != undef;
    }

    // These steps can miss before publishing an effect. Call markers
    // only count inlined operations and carry no live JS frame.
    fn replayable(s: *const Step) bool {
        return switch (s.op) {
            .target, .object, .number, .string, .field, .global, .captured, .lexical, .arithmetic, .select, .number_truth, .verified_call, .tail_transfer, .forwarded_call, .projected_return, .elided, .compare, .identity, .reference, .builtin, .math, .test_value => true,
            else => false,
        };
    }

    fn changesLayout(s: *const Step) bool {
        return switch (s.op) {
            .transition => true,
            .join => |j| j.effects.layout,
            .header => |h| if (h.closed) h.effects.layout else h.may_transition,
            else => false,
        };
    }
};

const Frame = struct {
    code: *bc.Code,
    parent: ?*const recovery.State,
    callee: Id,
    needed: live.Slots = .{ .narrow = &.{} },
    slots: [recovery.max_frame]Id = @splat(undef),
    pc: Index = 0,
    saved: ?*const recovery.State = null,
    // Pure projections have no observable JS frame. An exit uses
    // the already evaluated operands of the enclosing call or new.
    projection: bool = false,
    invocation: []const Id = &.{},
    first_tail: Index = bc.none,
    via_call: bool = false,

    fn checkpoint(f: *Frame, a: Allocator) Error!?*const recovery.State {
        return if (f.projection) f.parent else try f.save(a);
    }

    fn save(f: *Frame, a: Allocator) Error!*const recovery.State {
        if (f.saved) |s| return s;
        const regs = f.slots[0..f.code.regs];
        const saved = switch (f.needed) {
            inline else => |masks| try recovery.Binding.collect(a, regs, masks[f.pc]),
        };
        const s = try a.create(recovery.State);
        s.* = .{ .code = f.code, .pc = f.pc, .parent = f.parent, .slots = saved, .invocation = f.invocation, .first_tail = f.first_tail, .via_call = f.via_call };
        f.saved = s;
        return s;
    }
};

pub const Graph = struct {
    callback: ?struct { reg: Index, code: *bc.Code } = null,
    a: Allocator,
    owner: *bc.Program,
    pc: Index,
    // A chain of calls commits only the last result. Earlier results must
    // stay private and be dead by this continuation.
    next_pc: Index = bc.none,
    // Feedback and retries are keyed to the JS body even when the first
    // entry guard checks an outer Function.prototype.call.
    root: *bc.Code,
    // A resumable constructor always owns a real object, even when
    // the body eventually returns a replacement object.
    construction_receiver: Id = undef,
    steps: std.ArrayList(Step) = .empty,
    sources: std.ArrayList(recovery.Source) = .empty,
    // A shared definition keeps one location through the final use of
    // *any* of its names, including uses in nested recovery recipes.
    aliases: std.ArrayList(struct { id: Id, source: Id }) = .empty,
    kinds: std.ArrayList(Kind) = .empty,
    result: Id = undef,
    cursor: Id = none,
    work: usize = 0,
    reuse_budget: bool = false,
    deep_chain: bool = false,
    partial_site: ?*const bc.Inst = null,
    transfer_pc: Index = bc.none,
    recursive_exit: bool = false,
    reflect_arguments: bool = false,
    tier_controls: bool = false,
    widen_numbers: bool = false,
    absence: ?*const recovery.Retry.Absence = null,
    protectors: *const @import("protectors.zig").State,
    alternates: u8 = 0,
    depth: u8 = 0,
    calls: u16 = 0,
    fields: u16 = 0,
    writes: u16 = 0,
    elements: u16 = 0,
    loads_removed: u16 = 0,
    guards_removed: u16 = 0,
    bounds_removed: u16 = 0,
    branches_fused: u16 = 0,
    branches_threaded: u16 = 0,
    word_tests: u16 = 0,
    expressions_removed: u16 = 0,
    hoisted: u16 = 0,
    carried: u16 = 0,
    method: ?struct { loop: *const Loop, property: *const Property, by_path: bool } = null,
    pins_backing: bool = false,
    loops: u16 = 0,
    slots: u16 = 0,
    receivers: [2]Id = @splat(undef),
    slot_bases: [2]?*const Field = @splat(null),
    entry_slots: ?struct { id: Id, first: *const Field } = null,

    pub fn analyze(a: Allocator, caller: *const bc.Code, pc: Index, site: bc.Inst, vm: *const @import("vm.zig").Engine) error{OutOfMemory}!?Graph {
        return analyzeWithLocals(a, caller, pc, site, vm, .{});
    }

    pub fn analyzeWithLocals(a: Allocator, caller: *const bc.Code, pc: Index, site: bc.Inst, vm: *const @import("vm.zig").Engine, locals: LocalFacts) error{OutOfMemory}!?Graph {
        return analyzeSite(a, caller, pc, site, null, vm, locals);
    }

    pub fn analyzeForward(a: Allocator, caller: *const bc.Code, pc: Index, target: *bc.Code, vm: *const @import("vm.zig").Engine) error{OutOfMemory}!?Graph {
        const call = caller.insts[pc];
        const site = forwardSite(call, target) orelse return null;
        return analyzeSite(a, caller, pc, site, call, vm, .{});
    }

    fn analyzeSite(a: Allocator, caller: *const bc.Code, pc: Index, site: bc.Inst, forwarded: ?bc.Inst, vm: *const @import("vm.zig").Engine, locals: LocalFacts) error{OutOfMemory}!?Graph {
        if (site.op != .call and site.op != .construct) return null;
        if (site.d == bc.none or site.e > recovery.max_regs or (site.op == .construct and site.e == recovery.max_regs)) return null;
        const root = site.callTarget() orelse return null;
        const policy = recovery.Retry.policy(caller, pc, root);
        if (policy == .disabled) return null;
        // Avoid paying repeatedly for the same oversized subtree when
        // many parents optimize together. Every doubling of the target's
        // execution count opens a new attempt, as does a drop in heat.
        // Explicit tier requests and feedback-driven retries are exempt.
        const costly = max_work / 4;
        const budgeted = forwarded == null and site.op == .call and
            (caller.inline_retry == null or (root.heat >= vm.tier_threshold and !recovery.Retry.recorded(caller, pc, root))) and
            caller.tiering.request == .normal and !vm.options.dialect.native_syntax and vm.options.jit == .auto;
        const epoch = @as(u8, 32) - @clz(root.heat | 15);
        if (budgeted and root.inline_budget == epoch) return null;
        // An ordinary call's primary and polymorphic targets are traced
        // from the caller until its image retires. A different script may
        // own the root. Keep every nested body in that root's program, as
        // nested sites can clear their feedback while this image survives.
        // A constructor may index the caller's own extra target set.
        const owner = if (site.op == .call) root.owner else caller.owner;
        var seed = Graph{ .a = a, .owner = owner orelse return null, .pc = pc, .root = root, .reflect_arguments = vm.options.dialect.d8, .tier_controls = vm.options.dialect.native_syntax, .widen_numbers = policy == .widen, .protectors = vm.protectors };
        // A callback created for this invocation can select an arm at
        // a polymorphic call in the shared callee. This is a hint only.
        // Keep the ordinary code and realm guard at the nested call.
        if (site.op == .call and forwarded == null and pc > 0 and pc <= caller.insts.len and site.e > 0 and caller.owner == owner) {
            const prev = caller.insts[pc - 1];
            if (prev.op == .closure and prev.a >= site.d and prev.a - site.d < site.e and prev.b < caller.children.len) {
                seed.callback = .{ .reg = prev.a, .code = caller.children[prev.b] };
            }
        }
        seed.reuse_budget = budgeted;
        if (policy == .widen) seed.absence = recovery.Retry.absenceAt(caller, pc, root);
        // Reject ineligible roots even when no analysis memory is available.
        // This applies to both attempts, including the partial-call retry.
        if (site.op == .call and (site.extra_targets != 0 or !seed.eligible(root))) return null;
        // These arrays are individually bounded before insertion.
        // Place them together in the per-caller arena. A retry receives
        // the same empty buffers, and no resize copies the growing IR.
        const buffer = try a.create(struct {
            steps: [max_nodes]Step,
            sources: [max_values]recovery.Source,
            kinds: [max_values]Kind,
        });
        seed.steps = .initBuffer(&buffer.steps);
        seed.sources = .initBuffer(&buffer.sources);
        seed.kinds = .initBuffer(&buffer.kinds);
        if (policy == .widen) seed.transfer_pc = recovery.Retry.transferPC(caller, pc, root);
        var g = seed;
        g.build(site, forwarded) catch |err| switch (err) {
            error.Unsupported => {
                // A failed nested build may already have added edges,
                // effects and proofs. Start from an empty graph once,
                // cutting only the rarely taken call that rejected it.
                const cut = g.partial_site orelse {
                    if (budgeted and g.work >= costly) root.inline_budget = epoch;
                    return null;
                };
                const discarded = g.work;
                g = seed;
                g.partial_site = cut;
                g.build(site, forwarded) catch |second| switch (second) {
                    error.Unsupported => {
                        if (budgeted and discarded + g.work >= costly) root.inline_budget = epoch;
                        return null;
                    },
                    error.OutOfMemory => return error.OutOfMemory,
                };
            },
            error.OutOfMemory => return error.OutOfMemory,
        };
        if (forwarded == null) if (g.nextCall(caller, site, locals)) |consumer| {
            // A longer chain may run out of budget after modifying the
            // first call. Retry the ordinary adjacent call from scratch.
            if (consumer.pc + 1 < caller.insts.len and caller.insts[consumer.pc + 1].op == .write_local) {
                g.followCalls(caller, consumer, locals, true) catch |err| switch (err) {
                    error.OutOfMemory => return error.OutOfMemory,
                    error.Unsupported => {
                        g = seed;
                        g.build(site, null) catch |again| switch (again) {
                            error.Unsupported => return null,
                            error.OutOfMemory => return error.OutOfMemory,
                        };
                    },
                };
            }
            if (g.next_pc == bc.none) g.followCalls(caller, consumer, locals, false) catch |err| switch (err) {
                // The attempt can change field definitions and guards.
                // Rebuild the first call in the original bounded buffers.
                error.Unsupported => {
                    g = seed;
                    g.build(site, null) catch |again| switch (again) {
                        error.Unsupported => return null,
                        error.OutOfMemory => return error.OutOfMemory,
                    };
                },
                error.OutOfMemory => return error.OutOfMemory,
            };
        };
        const original = g.steps.items;
        if (g.loops != 0) try g.schedule(vm.realm);
        if (g.next_pc == bc.none) {
            try g.combineFieldChoices(original);
            try g.elideConstructors();
            try @import("jit_discard.zig").run(&g);
        }
        g.delayComparisons();
        g.allocate();
        if (g.slots > max_slots) return null;
        if (g.loops != 0) g.pinReceivers(original);
        return g;
    }

    /// Keep two frequently used receiver addresses in integer registers.
    /// A third register can hold one invariant input's named storage.
    /// Their tagged values retain the ordinary SSA locations for exits.
    /// Only a dominating object proof permits a dereference. The
    /// additional registers remain private to this region, and the
    /// write barrier, hole insertion and truth test preserve all three.
    noinline fn pinReceivers(g: *Graph, original: []const Step) void {
        // A positive score starts at the single definition of the value.
        // Other operations may call native helpers and clobber the pins.
        var scores: [max_values]u16 = @splat(0);
        for (g.steps.items, 0..) |s, i| switch (s.op) {
            .header => |loop| {
                for (loop.phi) |c| scores[c.result] = 1;
            },
            .field, .store => |p| {
                if (p.inherited != null or p.alternatives.len != 0) continue;
                if (g.sources.items[s.x] == .input) {
                    if (p.directSlot() and p.entry.embedded() == null) scores[s.x] += 1;
                } else if (scores[s.x] != 0 and !p.check_object and !s.prepared) scores[s.x] += 1;
                if (s.op == .field and s.result != undef and p.entry.shape != shapes.array) scores[s.result] = 1;
            },
            .element => {
                // A polymorphic scan can read several fields of each
                // new receiver. Retain its address at the definition.
                // The following lookup still checks the tagged value
                // before a field is allowed to use the address.
                const method = g.method orelse continue;
                if (!method.by_path or s.result == undef or i + 1 >= g.steps.items.len) continue;
                const next = g.steps.items[i + 1];
                if (next.op == .property and next.op.property == method.property and next.x == s.result)
                    scores[s.result] = 1;
            },
            .literal_select, .argument_index, .put_element, .test_value => {},
            .target, .alternate, .object, .same_receiver, .number, .string, .property, .prototype, .dense_guard, .global, .captured, .arithmetic, .word_test, .select, .number_select, .number_truth, .verified_call, .forwarded_call, .tail_transfer, .protector, .elided, .back, .copy, .edge, .join, .compare, .identity, .reference, .builtin, .receiver_test, .tail_invoke, .exit => {},
            else => return,
        };
        var entry_score: u16 = 5;
        for (scores[0..g.sources.items.len], 0..) |score, id| {
            if (g.sources.items[id] == .input) {
                if (score <= entry_score) continue;
                const first = g.initialSlots(@intCast(id)) orelse continue;
                g.entry_slots = .{ .id = @intCast(id), .first = first };
                entry_score = score;
                continue;
            }
            if (score < 4 or score <= scores[g.receivers[1]]) continue;
            if (score > scores[g.receivers[0]]) {
                g.receivers[1] = g.receivers[0];
                g.receivers[0] = @intCast(id);
            } else g.receivers[1] = @intCast(id);
        }
        for (g.receivers, 0..) |id, i| {
            if (id != undef) g.slot_bases[i] = g.slotBase(original, id);
        }
    }

    /// Capture a caller's external fields only after its first layout
    /// guard, on the straight-line prefix common to every later path.
    /// Eligible regions cannot replace an object's named storage.
    fn initialSlots(g: *const Graph, id: Id) ?*const Field {
        for (g.steps.items) |s| {
            if (s.alternate != null) return null;
            switch (s.op) {
                .header, .back, .edge, .alternate, .join => return null,
                .store => if (s.x == id) return null,
                .field => |field| {
                    if (s.x != id) continue;
                    if (!field.check_shape or field.shapes.n != 1 or field.inherited != null or field.alternatives.len != 0 or
                        field.entry.embedded() != null or field.entry.shape == shapes.array) return null;
                    return field;
                },
                else => {},
            }
        }
        return null;
    }

    /// For a wide object it can be cheaper to cache the slot vector
    /// itself. All uses must follow a single dominating access. The
    /// prev links still refer to the graph before scheduling. A moved
    /// field gets fresh guards and cannot qualify as a direct slot.
    fn slotBase(g: *const Graph, original: []const Step, id: Id) ?*const Field {
        var anchor: ?*const Field = null;
        var uses: usize = 0;
        for (g.steps.items) |s| {
            if (s.x != id) continue;
            const field = switch (s.op) {
                .field, .store => |p| if (p.directSlot() and p.entry.embedded() == null) p else continue,
                else => continue,
            };
            if (anchor) |first| {
                var at = s.prev;
                while (at != none) : (at = original[at].prev) {
                    const step = original[at];
                    if (step.x != id) continue;
                    switch (step.op) {
                        .field, .store => |p| if (p == first) break,
                        else => {},
                    }
                } else return null;
            } else anchor = field;
            uses += 1;
        }
        return if (uses >= 3) anchor else null;
    }

    // A linked traversal may revisit a handful of receivers. Retain
    // the successfully checked tagged identities for one loop entry.
    // A hit bypasses the null test and the receiver, shape, realm and
    // prototype proof. The method itself was loaded in the preheader.
    pub fn checkedHeader(steps: []const Step) ?usize {
        for (steps, 0..) |s, i| {
            if (s.op != .header or i + 3 >= steps.len) continue;
            const loop = s.op.header;
            if (loop.effects.layout or loop.entry.code.peak_backedges < 32) continue;
            const test_op = steps[i + 1];
            if (test_op.op != .receiver_test or test_op.op.receiver_test.loose or steps[i + 2].op != .edge) continue;
            const proof = steps[i + 3];
            if (proof.op != .property or !proof.prepared or proof.result != 0 or proof.y == 0 or proof.x != test_op.x) continue;
            for (loop.phi) |c| if (c.result == proof.x) return i;
        }
        return null;
    }

    pub fn pinned(g: *const Graph, id: Id) ?u1 {
        if (id == undef) return null;
        if (id == g.receivers[0]) return 0;
        if (id == g.receivers[1]) return 1;
        return null;
    }

    const Move = struct {
        head: Id = none,
        base: Id = none,
        alias: Id = undef,
        distinct: Id = undef,
        prototype: Id = undef,
        proof: bool = false,
        capture: bool = false,
        proven: bool = false,
        dense: ?u16 = null,
        check_backing: bool = false,
    };

    /// A checked path through a loop input can supply the same live
    /// prototype for receivers loaded later in the loop. Keep a bounded
    /// table of distinct slots. No weak address is used as a JS value.
    const LoopPaths = struct {
        entries: [registers]Id = undefined,
        len: usize = 0,
        independent: usize = 0,

        // Use only dominating, single-layout accesses as candidates.
        // A shape says nothing about the prototype. The preheader must
        // still check the whole path and every live receiver must match
        // its own expected shape and the checked prototype.
        fn input(steps: []const Step, loop: *const Loop, shape: u32) Id {
            var at = steps[loop.start].prev;
            while (at != none) : (at = steps[at].prev) {
                const earlier = steps[at];
                if (earlier.op == .header or earlier.changesLayout()) break;
                if (earlier.x == undef or earlier.x >= loop.incoming) continue;
                const set = switch (earlier.op) {
                    .property => |read| read.shapes,
                    .field, .store => |field| if (field.inherited == null) field.shapes else continue,
                    else => continue,
                };
                if (set.n == 1 and set.ids[0] == shape) return earlier.x;
            }
            return none;
        }

        // A receiver shared by several methods can have more than
        // one layout in this loop. Do not impose one arm's narrower
        // checks before dispatch (or even before the first trip).
        fn narrows(steps: []const Step, loop: *const Loop, part: Step) bool {
            const expected = part.op.property.path;
            var at = part.prev;
            while (at != none and at > loop.start) : (at = steps[at].prev) {
                const prior = steps[at];
                if (prior.x != part.x or prior.op != .property) continue;
                for (prior.op.property.alternatives) |path| {
                    if (path.layout != expected.layout or (path.depth != 0 and path.links[0] != expected.links[0])) return true;
                }
            }
            return false;
        }

        fn plan(table: *LoopPaths, g: *Graph, move: []Move, loop: *const Loop, j: usize, writes: Effects, proofs: *usize, hoisted_base: bool) !bool {
            const steps = g.steps.items;
            const part = steps[j];
            const p = part.op.property;
            if (p.alternatives.len != 0 or p.path.depth == 0) return false;
            if (!p.stable(writes, steps[loop.start + 1 .. loop.end])) return false;

            // A dictionary receiver has an individual revision. Move
            // only a complete lookup on an invariant receiver, with no
            // path sharing based on its common dictionary shape.
            if (p.path.layout == null) {
                if (!hoisted_base or writes.layout or p.path.own == 0 or table.independent >= 3) return false;
                move[j] = .{ .head = loop.start, .base = g.scheduledSource(part.x) };
                table.independent += 1;
                return true;
            }
            // Dense resizing can replace an array's element backing.
            // Its separately stored named properties and prototype path
            // stay valid on this exact receiver until a layout change.
            // Never extrapolate an external layout to another receiver.
            if (p.path.layout.?.external and
                (writes.layout or g.widen_numbers or (part.x >= loop.incoming and !hoisted_base))) return false;
            var m = Move{ .head = loop.start };
            if (part.x < loop.incoming or hoisted_base) {
                m.base = g.scheduledSource(part.x);
                // A previous load on the very same loop invariant has
                // already checked this entire path. The slot for another
                // key needs a fresh load but no repeated link guards.
                for (table.entries[0..table.len]) |k| {
                    if (move[k].base != m.base) continue;
                    const earlier = steps[k].op.property;
                    if (!pathCovers(earlier.path, p.path)) continue;
                    m.proven = true;
                    if (earlier.path.address == p.path.address and std.mem.eql(u8, earlier.key, p.key)) {
                        m.alias = steps[k].result;
                        break;
                    }
                }
            } else {
                // On a retry the initial receiver can be null (zero
                // trips) or match a different dispatch arm. Keep the
                // lookup under its original control dependence.
                if (g.widen_numbers or narrows(steps, loop, part)) return false;
                for (loop.phi) |c| {
                    if (part.x == c.result and c.input != undef and c.input < loop.incoming) m.base = c.input;
                }
                m.proof = !p.validated;
                if (m.proof and proofs.* + steps.len >= g.steps.capacity) return false;
                // Compare each actual receiver against a live prototype,
                // even if its shape matches the initial receiver. Extend
                // this proof to a sibling receiver only while the entire
                // loop preserves layouts and the preheader checks the
                // same first link. Deeper paths get their own chain check.
                if (!writes.layout and !g.widen_numbers) for (table.entries[0..table.len]) |k| {
                    if (move[k].prototype == undef) continue;
                    const earlier = steps[k].op.property;
                    if (earlier.path.layout != p.path.layout or earlier.path.links[0] != p.path.links[0]) continue;
                    m.base = move[k].base;
                    m.prototype = move[k].prototype;
                    m.proven = pathCovers(earlier.path, p.path);
                    if (m.proven and earlier.path.address == p.path.address and std.mem.eql(u8, earlier.key, p.key)) {
                        m.alias = steps[k].result;
                        break;
                    }
                };
                if (m.base == none and m.proof and !writes.layout and !g.widen_numbers)
                    m.base = input(steps, loop, p.path.layout.?.id);
            }
            if (m.base == none) return false;
            if (m.alias != undef) {
                try g.aliases.append(g.a, .{ .id = part.result, .source = m.alias });
                g.loads_removed += 1;
                g.guards_removed += 1;
            } else {
                if (table.len == table.entries.len) return false;
                if (m.prototype == undef and !m.proven) {
                    if (table.independent == 3) return false;
                    table.independent += 1;
                    if (m.proof and !writes.layout and proofs.* + steps.len + 1 < g.steps.capacity and g.sources.items.len < max_values) {
                        m.prototype = g.value(.{ .spill = 0 }, .object) catch |err| switch (err) {
                            error.Unsupported => unreachable,
                            error.OutOfMemory => return error.OutOfMemory,
                        };
                        m.capture = true;
                        proofs.* += 1;
                    }
                }
                table.entries[table.len] = @intCast(j);
                table.len += 1;
            }
            proofs.* += @intFromBool(m.proof);
            move[j] = m;
            return true;
        }
    };

    // Each hoisted copy points directly to the first definition. Track
    // through that copy when a later read uses it as a receiver.
    fn scheduledSource(g: *const Graph, id: Id) Id {
        for (g.aliases.items) |alias| if (alias.id == id) return alias.source;
        return id;
    }

    // The initial read can be in the caller, before the loop. Only
    // reuse it on a dominating path, with the same proof the hoisted
    // load would establish. Keep array length loads available to carry
    // the extra backing check for induction variables.
    fn entryRead(g: *const Graph, cursor: Id, part: *const Step) ?Id {
        const base = g.scheduledSource(part.x);
        const key = switch (part.op) {
            .global => |p| p.name,
            .field => |p| if (p.entry.shape != shapes.array) p.key else return null,
            else => unreachable,
        };
        var at = cursor;
        const steps = g.steps.items;
        while (at != none) : (at = steps[at].prev) {
            const prev = steps[at];
            switch (prev.op) {
                .header => return null,
                .global => |p| if (part.op != .global or !std.mem.eql(u8, p.name, key)) continue,
                .field => |p| {
                    if (part.op != .field or prev.x != base or p.inherited != null or p.alternatives.len != 0 or
                        !std.mem.eql(u8, p.key, key) or !part.op.field.shapes.covers(p.shapes)) continue;
                },
                else => continue,
            }
            const between = steps[at + 1 .. cursor + 1];
            const writes = Effects.range(between);
            if (writes.affectsLoop(between, key)) return null;
            if (part.op == .field and writes.layout and !Effects.transitionsAreLocal(between)) return null;
            return g.scheduledSource(prev.result);
        }
        return null;
    }

    fn proveDense(g: *Graph, part: *Step, in_range: bool) void {
        if (!part.array_proven) g.guards_removed += 1;
        if (in_range) g.bounds_removed += 1;
        part.array_proven = true;
        part.checked = in_range;
        switch (part.op) {
            .element, .put_element => |*access| {
                if (access.check_object) g.guards_removed += 1;
                access.check_object = false;
            },
            else => unreachable,
        }
    }

    // The physical backing can be shorter than the JavaScript length.
    // Attach that check to the same read that supplied the upper bound.
    // An earlier read must dominate the header, keep its own recovery
    // point and still describe the array on entry to the loop.
    fn coverLength(g: *Graph, loop: *const Loop, move: []Move, fields: []const Id, receiver: Id, limit: Id) error{OutOfMemory}!bool {
        const base = g.scheduledSource(receiver);
        const length = g.scheduledSource(limit);
        const steps = g.steps.items;
        for (fields) |k| {
            const read = steps[k];
            if (read.result != length or read.op.field.entry.shape != shapes.array or move[k].base != base) continue;
            move[k].check_backing = true;
            return true;
        }
        if (length >= loop.incoming or g.sources.items[length] != .spill) return false;
        var at = steps[loop.start].prev;
        while (at != none) : (at = steps[at].prev) {
            const read = &steps[at];
            if (read.op == .header) return false;
            if (read.result != length) continue;
            if (read.op != .field or read.before == null or read.alternate != null or move[at].head != none or
                g.scheduledSource(read.x) != base) return false;
            const p = read.op.field;
            if (p.entry.shape != shapes.array or p.alternatives.len != 0 or p.inherited != null) return false;
            const between = Effects.range(steps[at + 1 .. loop.start]);
            if (between.resize or between.layout) return false;
            if (!p.check_backing) {
                const guarded = try g.a.create(Field);
                guarded.* = p.*;
                guarded.check_backing = true;
                read.op.field = guarded;
            }
            return true;
        }
        return false;
    }

    fn reuseEntry(g: *Graph, move: *Move, loop: *const Loop, part: *const Step, id: Id) error{OutOfMemory}!void {
        try g.aliases.append(g.a, .{ .id = part.result, .source = id });
        move.* = .{ .head = loop.start, .alias = id };
        g.loads_removed += 1;
        g.guards_removed += 1;
    }

    // A closure can itself come from a hoisted load. An earlier guard
    // for that exact value moves to the same preheader, before its uses.
    // A guard left on one arm of the loop cannot authorize a cell read.
    fn entryTarget(g: *const Graph, loop: *const Loop, prev: Id, callee: Id, move: []const Move, checks: []const Id) ?*bc.Code {
        const source = g.scheduledSource(callee);
        const earlier = checks[source];
        if (earlier != none and move[earlier].head == loop.start) return g.steps.items[earlier].op.target;
        if (source >= loop.incoming) return null;
        const proof = g.calleeProof(prev, source) orelse return null;
        return if (proof.op == .target) proof.op.target else null;
    }

    /// Schedule binding and property loads and their checks in the
    /// outermost safe preheader. No successful operation can run JS.
    /// Check all stores in the loop, including nested calls and paths
    /// taken only after the first trip. A speculative miss must resume
    /// before *any* loop effect, even for a zero-trip loop.
    fn schedule(g: *Graph, realm: *const @import("vm.zig").Realm) error{OutOfMemory}!void {
        const steps = g.steps.items;
        const move = try g.a.alloc(Move, steps.len);
        @memset(move, .{});
        // Numeric loop invariants used in indexing, comparisons and stores can
        // be checked once and rematerialized from their exact bits. They
        // then consume no register over the backedge. Widen on retraining.
        var immediates = std.StaticBitSet(max_values).empty;
        if (!g.widen_numbers) for (steps) |s| switch (s.op) {
            .element, .put_element, .view, .store => immediates.set(s.y),
            .arithmetic => |op| switch (op) {
                .band, .bor, .bxor, .shl, .shr, .ushr => immediates.set(s.y),
                else => {},
            },
            .compare => |op| switch (op) {
                .eq, .ne, .strict_eq, .strict_ne => {
                    immediates.set(s.x);
                    immediates.set(s.y);
                },
                else => {},
            },
            else => {},
        };
        var proofs: usize = 0;
        var origins: [max_values]Id = @splat(none);
        var target_checks: [max_values]Id = @splat(none);
        for (steps, 0..) |s, i| {
            if (s.op != .header) continue;
            const loop = s.op.header;
            const body = steps[i + 1 .. loop.end];
            const writes = loop.effects;
            // An addition to a new instance never changes a shape
            // visible on loop entry. Long-lived checks live outside
            // the register prefix clobbered by a transition helper.
            const stable_entry = !writes.layout or Effects.transitionsAreLocal(body);
            var bindings: [registers]Id = undefined;
            var count: usize = 0;
            var live_bindings: usize = 0;
            var lifted = LoopPaths{};
            var fields: [registers / 2]Id = undefined;
            var field_count: usize = 0;
            var arrays_checked: [registers / 2]Id = undefined;
            var array_count: usize = 0;
            var numeric_checks = std.StaticBitSet(max_values).empty;
            scan: for (body, i + 1..) |part, j| {
                if (move[j].head != none) continue;
                switch (part.op) {
                    .captured => {
                        // Reading the cell dereferences the actual closure.
                        // Its code guard must dominate loop entry, even if
                        // the original read was on a conditional arm.
                        if (g.widen_numbers or writes.captures or live_bindings >= registers / 2) continue;
                        if (part.x >= loop.incoming and origins[part.x] != loop.start) continue;
                        const checked = g.entryTarget(loop, s.prev, part.x, move, &target_checks) orelse continue;
                        const state = part.before orelse continue;
                        if (checked != state.code) continue;
                        origins[part.result] = loop.start;
                        live_bindings += 1;
                    },
                    .builtin => {
                        if (g.widen_numbers or writes.layout) continue;
                        if (part.x >= loop.incoming and origins[part.x] != loop.start) continue;
                    },
                    .bound_argument => {
                        // Each private prefix load follows either the exact
                        // wrapper check or the previous load in the prefix.
                        const prior = steps[j - 1];
                        if (move[j - 1].head != loop.start or prior.x != part.x or
                            (prior.op != .builtin and prior.op != .bound_argument)) continue;
                        origins[part.result] = loop.start;
                    },
                    .global => |binding| {
                        if (writes.affectsLoop(body, binding.name)) continue;
                        // These branches may have come from different
                        // callees. Every read names the same realm binding
                        // after its callee and environment checks. Share
                        // the preheader load even across disjoint arms.
                        for (bindings[0..count]) |k| {
                            const earlier = steps[k];
                            if (!std.mem.eql(u8, binding.name, earlier.op.global.name)) continue;
                            try g.reuseEntry(&move[j], loop, &part, earlier.result);
                            origins[part.result] = loop.start;
                            continue :scan;
                        }
                        if (g.entryRead(s.prev, &part)) |id| {
                            try g.reuseEntry(&move[j], loop, &part, id);
                            origins[part.result] = loop.start;
                            continue;
                        }
                        // A stale cache can still run behind a branch. Moving
                        // it forces a preheader exit even on zero trips and
                        // on arms that will never refresh that binding.
                        if (!currentBinding(binding.cache, realm)) continue;
                        // Keep the limit on live values separate from
                        // the limit on the amount of preheader code.
                        if (count >= bindings.len) continue;
                        if (!immediates.isSet(part.result) or bindingNumber(binding.cache, realm) == null) {
                            if (live_bindings >= registers / 2) continue;
                            live_bindings += 1;
                        }
                        bindings[count] = @intCast(j);
                        origins[part.result] = loop.start;
                        count += 1;
                    },
                    .field => |p| {
                        // A preheader has none of the body's checks. Move
                        // only plain data loads whose receiver is already
                        // available and whose shape and value stay fixed.
                        if (g.widen_numbers or !stable_entry or p.inherited != null or p.alternatives.len != 0) continue;
                        if (part.x >= loop.incoming and origins[part.x] != loop.start) continue;
                        const base = g.scheduledSource(part.x);
                        // Compare the live objects before the first iteration.
                        // Different SSA values alone do not rule out aliases.
                        const writer = switch (writes.writerFor(body, p.key)) {
                            .absent => undef,
                            .unknown => continue,
                            .receiver => |id| blk: {
                                if (id >= loop.incoming and origins[id] != loop.start) continue;
                                const other = g.scheduledSource(id);
                                if (other == base) continue;
                                break :blk other;
                            },
                        };
                        for (fields[0..field_count]) |k| {
                            const first = steps[k];
                            if (move[k].base != base or !std.mem.eql(u8, first.op.field.key, p.key)) continue;
                            // Later unchecked reads can rely on the second
                            // load's shape set, even on another branch.
                            if (!p.shapes.covers(first.op.field.shapes)) continue;
                            try g.reuseEntry(&move[j], loop, &part, first.result);
                            origins[part.result] = loop.start;
                            continue :scan;
                        }
                        if (writer == undef) {
                            if (g.entryRead(s.prev, &part)) |id| {
                                try g.reuseEntry(&move[j], loop, &part, id);
                                origins[part.result] = loop.start;
                                continue;
                            }
                        }
                        if (field_count == fields.len) continue;
                        if (writer != undef) {
                            if (steps.len + proofs + 1 >= g.steps.capacity) continue;
                            move[j].distinct = writer;
                            proofs += 1;
                        }
                        move[j].base = base;
                        fields[field_count] = @intCast(j);
                        field_count += 1;
                        origins[part.result] = loop.start;
                    },
                    .test_value => |kind| {
                        // A successful region cannot call a host function or
                        // create an undetectable object. A single check at
                        // loop entry therefore covers all loose null tests,
                        // including receiver guards on later iterations.
                        if (kind != .loosely_null or !g.protectors.no_html_dda or g.widen_numbers) continue;
                        if (!loop.check_detectable) {
                            if (proofs + steps.len >= g.steps.capacity) continue;
                            loop.check_detectable = true;
                            g.hoisted += 1;
                            proofs += 1;
                        }
                        steps[j].op.test_value = .nullish;
                        g.guards_removed += 1;
                        continue;
                    },
                    .element, .put_element => |d| {
                        if (g.widen_numbers or !stable_entry or writes.resize or part.checked) continue;
                        if (part.x >= loop.incoming and origins[part.x] != loop.start) continue;
                        const minimum = if (part.insertion == null) d.minimum else 0;
                        // The length and element can come from different
                        // inlined functions, even on opposite sides of
                        // the loop header. Match the exact array ID.
                        const bound = if (minimum == 0 and part.insertion == null) g.inductionBound(loop, .{ .access = &part }) else null;
                        if (bound != null and !bound.?.inclusive and try g.coverLength(loop, move, fields[0..field_count], part.x, bound.?.id)) {
                            g.proveDense(&steps[j], true);
                            continue;
                        }
                        if (part.array_proven and minimum == 0) continue;

                        // A shared guard checks the backing length, not
                        // JS length. Sparse arrays can have fewer slots.
                        // Stores can still fill holes through an alias.
                        const base = g.scheduledSource(part.x);
                        const guard = for (arrays_checked[0..array_count]) |k| {
                            if (move[k].base == base) break &move[k];
                        } else blk: {
                            if (array_count == arrays_checked.len) continue;
                            arrays_checked[array_count] = @intCast(j);
                            array_count += 1;
                            move[j] = .{ .head = loop.start, .base = base, .dense = 0 };
                            proofs += 1;
                            g.hoisted += 1;
                            break :blk &move[j];
                        };
                        guard.dense = @max(guard.dense.?, minimum);
                        g.proveDense(&steps[j], minimum != 0);
                        continue;
                    },
                    .property => |p| {
                        // A repeated receiver has the same method throughout
                        // this loop unless a store can affect the name or
                        // layout. Every successful step excludes JS and GC.
                        // Indexed walks often visit many distinct objects with
                        // just two paths. Charge the table setup to a long
                        // trained scan, keeping short two-way dispatch direct.
                        const prev = steps[j - 1];
                        const by_path = prev.op == .element and prev.result == part.x;
                        const scan = by_path and loop.entry.code.peak_backedges >= 16;
                        if (g.method == null and !writes.layout and part.x >= loop.incoming and
                            (p.alternatives.len >= 3 or (scan and p.alternatives.len == 2)) and
                            p.singleLinkSet() and p.stable(writes, body) and
                            j + 1 < loop.end and steps[j + 1].op == .target and steps[j + 1].x == part.result)
                        {
                            // An indexed scan often visits distinct objects
                            // with the same layout and prototype. A linked
                            // traversal can instead revisit one receiver.
                            g.method = .{ .loop = loop, .property = p, .by_path = by_path };
                        }
                        const hoisted_base = stable_entry and !g.widen_numbers and origins[part.x] == loop.start;
                        if (!try lifted.plan(g, move, loop, j, writes, &proofs, hoisted_base)) continue;
                        origins[part.result] = loop.start;
                        if (move[j].alias != undef) continue;
                    },
                    .target => {
                        if (part.alternate != null or origins[part.x] != loop.start) continue;
                        const state = part.before orelse continue;
                        const site = state.code.insts[state.pc];
                        // For a forwarded constructor the auxiliary target
                        // describes its initializer. Moving the exact code
                        // guard still leaves the prototype and initializer
                        // checks on each allocation that materializes.
                        if (site.op == .construct) {
                            if (!stable_entry or site.callTarget() != part.op.target) continue;
                        } else if (site.op != .call or site.extra_targets != 0) continue;

                        // Each alias names the original preheader value.
                        // A matching target check there dominates all the
                        // arms, including calls in separate inlined bodies.
                        const source = g.scheduledSource(part.x);
                        const earlier = target_checks[source];
                        if (earlier != none and move[earlier].head == loop.start) {
                            // Keep conflicting targets on their own paths.
                            if (steps[earlier].op.target != part.op.target) continue;
                            move[j] = .{ .head = loop.start, .proven = true };
                            g.guards_removed += 1;
                            continue;
                        }
                        if (source < loop.incoming) if (g.calleeProof(s.prev, source)) |prior| {
                            if (prior.op != .target or prior.op.target != part.op.target) continue;
                            move[j] = .{ .head = loop.start, .proven = true };
                            g.guards_removed += 1;
                            continue;
                        };
                        target_checks[source] = @intCast(j);
                    },
                    .construct => |alloc| {
                        // Reserve a check only after proving the constructor
                        // target on every path into this loop. A write to a
                        // prototype or a forwarding method cancels the proof.
                        if (g.tier_controls or !stable_entry or part.alternate != null or part.y != undef or
                            part.result == g.result or part.result == g.construction_receiver or alloc.program != .instance or
                            alloc.parents.items.len != 0 or alloc.literal != null or
                            proofs + steps.len + 1 >= g.steps.capacity) continue;
                        const state = part.before orelse continue;
                        const site = state.code.insts[state.pc];
                        if (site.op != .construct) continue;
                        const checked = g.entryTarget(loop, s.prev, part.x, move, &target_checks) orelse continue;
                        if (checked != site.callTarget()) continue;
                        if (writes.affects("prototype")) continue;
                        if (alloc.program.instance.forwarded) |*method| {
                            if (writes.affects("apply") or writes.affects(method.key)) continue;
                        }
                        move[j].head = loop.start;
                        proofs += 1;
                        continue;
                    },
                    .number => {
                        if (origins[part.x] != loop.start) continue;
                        numeric_checks.set(part.x);
                    },
                    .arithmetic => |op| {
                        // Operands must be ready and numeric at entry.
                        // A type check inside a conditional arm cannot
                        // justify speculative arithmetic before the loop.
                        if (g.widen_numbers or part.branch != null or part.alternate != null) continue;
                        switch (op) {
                            .add, .sub, .mul, .div => {},
                            else => continue,
                        }
                        for ([_]Id{ part.x, part.y }) |id| {
                            if (g.numericLiteral(id)) continue;
                            if (id >= loop.incoming and origins[id] != loop.start) continue :scan;
                            if (g.kinds.items[id] != .number and !numeric_checks.isSet(id)) continue :scan;
                        }
                        origins[part.result] = loop.start;
                    },
                    else => continue,
                }
                move[j].head = loop.start;
                g.hoisted += 1;
            }
        }
        if (g.hoisted == 0 and g.carried == 0 and g.aliases.items.len == 0) return;
        for (g.aliases.items) |alias| {
            if (immediates.isSet(alias.id)) immediates.set(alias.source);
        }
        // In addition to promoted loop loads, a factory can leave
        // several dead stores. Count every omitted step exactly once.
        const scheduled = try g.a.alloc(Step, steps.len + proofs - g.aliases.items.len);
        var dest: usize = 0;
        var omitted: usize = 0;
        for (steps, 0..) |s, i| {
            if (s.op == .elided) {
                omitted += 1;
                continue;
            }
            if (s.op == .number and g.numericLiteral(s.x)) {
                omitted += 1;
                g.guards_removed += 1;
                continue;
            }
            if (move[i].head != none and move[i].dense == null and s.op != .construct) {
                if (move[i].proof) {
                    scheduled[dest] = s;
                    scheduled[dest].result = undef; // Check only. The slot is already loaded.
                    if (move[i].prototype != undef) {
                        // The preheader checked every link. Without layout
                        // changes or JS reentry, matching the live immediate
                        // prototype proves the same suffix, at any depth.
                        // The prototype is a tagged, live SSA operand,
                        // never a weak address embedded in machine code.
                        scheduled[dest].y = move[i].prototype;
                        g.guards_removed += s.op.property.path.depth;
                    }
                    dest += 1;
                }
                continue;
            }
            if (s.op == .header) {
                const loop = s.op.header;
                const start = dest;
                var numbers = std.StaticBitSet(max_values).empty;
                if (loop.check_detectable) {
                    scheduled[dest] = .{ .op = .{ .protector = .no_html_dda }, .before = loop.entry };
                    dest += 1;
                }
                for (steps[i + 1 .. loop.end], i + 1..) |part, j| {
                    if (move[j].head != i) continue;
                    if (part.op == .construct) {
                        part.op.construct.check_at = @intCast(dest);
                        scheduled[dest] = .{ .op = .elided, .before = loop.entry };
                        dest += 1;
                        continue;
                    }
                    if (move[j].distinct != undef) {
                        scheduled[dest] = .{ .op = .same_receiver, .invert = true, .x = move[j].base, .y = move[j].distinct, .before = loop.entry };
                        dest += 1;
                    }
                    if (move[j].dense) |minimum| {
                        scheduled[dest] = .{ .op = .{ .dense_guard = minimum }, .x = move[j].base, .before = loop.entry };
                        dest += 1;
                        continue;
                    }
                    if (move[j].alias != undef) {
                        // A value guard on the first read specializes
                        // every copy, even those on different arms.
                        const id = move[j].alias;
                        if (g.numericLiteral(id)) g.sources.items[part.result] = g.sources.items[id];
                        continue;
                    }
                    if (part.op == .number) {
                        if (g.numericLiteral(part.x)) continue;
                        const input = g.scheduledSource(part.x);
                        if (numbers.isSet(input)) {
                            g.guards_removed += 1;
                            omitted += 1;
                            continue;
                        }
                        numbers.set(input);
                    }
                    if (part.op == .target and move[j].proven) {
                        scheduled[dest] = .{ .op = .verified_call };
                        dest += 1;
                        continue;
                    }
                    scheduled[dest] = part;
                    scheduled[dest].before = loop.entry;
                    if (part.op == .global and immediates.isSet(part.result))
                        g.specializeBinding(&scheduled[dest], realm);
                    if (part.op == .field) {
                        const field = try g.a.create(Field);
                        field.* = part.op.field.*;
                        field.check_object = true;
                        field.check_shape = true;
                        // Every preheader load dominates the following
                        // ones. Match SSA identities after aliasing. A
                        // narrower layout set still needs its own test.
                        const input = move[j].base;
                        g.reuseFieldChecks(field, input, scheduled[start..dest]);
                        field.check_backing = move[j].check_backing;
                        scheduled[dest].op = .{ .field = field };
                    }
                    if (part.op == .property) {
                        // Only preheader checks are available here. An
                        // earlier slot on the very same checked path
                        // covers every link but not the new slot value.
                        const p = try g.a.create(Property);
                        p.* = part.op.property.*;
                        p.validated = move[j].proven;
                        if (p.validated) g.guards_removed += 3 + p.path.depth;
                        p.check_object = true;
                        p.check_shape = true;
                        p.check_realm = true;
                        scheduled[dest].op = .{ .property = p };
                        scheduled[dest].x = move[j].base;
                        if (move[j].capture) {
                            dest += 1;
                            scheduled[dest] = .{ .op = .prototype, .x = move[j].base, .result = move[j].prototype };
                        }
                    }
                    dest += 1;
                }
                const checks = scheduled[start..dest];
                const body = steps[i + 1 .. loop.end];
                try g.refineStores(s.prev, checks, body);
                if (!loop.effects.resize) g.refineBounds(loop, checks, body);
            }
            scheduled[dest] = s;
            dest += 1;
        }
        std.debug.assert(dest + omitted == scheduled.len);
        g.steps = .fromOwnedSlice(scheduled);
        g.steps.items.len = dest;
    }

    // Scheduling can specialize a global index or loop limit. Strengthen
    // the check on its exact array only after the expected values and
    // aliases are installed. Keep the hole test at the actual access.
    fn refineBounds(g: *Graph, loop: *Loop, checks: []Step, body: []Step) void {
        std.debug.assert(!loop.effects.resize);
        var candidate: ?*Step = null;
        var best: usize = 1;
        for (checks) |*check| {
            if (check.op != .dense_guard) continue;
            var reads: usize = 0;
            for (body) |*s| {
                if (s.op != .element and s.op != .put_element) continue;
                if (g.scheduledSource(s.x) != check.x) continue;
                if (s.op == .element and s.array_proven) reads += 1;
                if (s.checked or s.insertion != null) continue;
                const index = g.sources.items[s.y].fixedIndex() orelse g.inductionLimit(loop, s) orelse continue;
                if (index >= std.math.maxInt(u16)) continue;
                check.op.dense_guard = @max(check.op.dense_guard, @as(u16, @intCast(index + 1)));
                s.checked = true;
                g.bounds_removed += 1;
            }
            if (reads > best) {
                candidate = check;
                best = reads;
            }
        }
        // Prefer a long scan with repeated reads. The preheader
        // dominates each use and the loop cannot
        // replace or shrink this buffer. An in-place insertion into
        // spare capacity can grow it, so the old length is only a
        // lower bound. A newly reached slot uses ordinary recovery.
        if (g.pins_backing or loop.entry.code.peak_backedges < 16) return;
        const guard = candidate orelse return g.selectScan(loop, checks, body);
        g.pins_backing = true;
        guard.backing = 0;
        for (body) |*s| {
            if (s.op != .element or !s.array_proven or g.scheduledSource(s.x) != guard.x) continue;
            if (s.op.element.check_object) {
                g.guards_removed += 1;
                s.op.element.check_object = false;
            }
            s.backing = 0;
        }
    }

    // Start a cursor on a checked backing store only for a zero-based
    // walk with unit steps. The check must dominate the backedge even on
    // paths that skip the load. Keep the JS index for uses and recovery.
    fn selectScan(g: *Graph, loop: *Loop, checks: []Step, body: []Step) void {
        for (body) |s| if (s.op == .header or s.op == .back) return;
        for (loop.phi) |carry| {
            if (g.sources.items[carry.input].fixedIndex() != 0) continue;
            const index = carry.result;
            const bound = g.inductionBound(loop, .{ .backedge = index }) orelse continue;
            if (bound.inclusive) continue;
            const length = for (checks) |*s| {
                if (s.result == bound.id and s.op == .field and s.alternate == null) break s;
            } else continue;
            const p = length.op.field;
            if (!p.check_backing or p.entry.shape != shapes.array or
                p.alternatives.len != 0 or p.inherited != null) continue;
            const base = g.scheduledSource(length.x);
            var used = false;
            for (body) |*s| {
                if (s.op != .element or s.y != index or !s.checked or !s.array_proven or
                    s.op.element.check_object or s.insertion != null or g.scheduledSource(s.x) != base) continue;
                s.backing = 0;
                s.at_cursor = true;
                used = true;
            }
            if (!used) continue;
            g.pins_backing = true;
            loop.advance_backing = true;
            length.backing = 0;
            for (body) |*s| {
                if (s.op == .compare and s.op.compare == .lt and s.x == index and s.y == length.result)
                    s.backing = 0;
            }
            return;
        }
    }

    // A single integral recurrence proves the lower bound. Only a
    // dominating comparison with a finite upper bound can remove both
    // the numeric conversion check and the backing length check.
    fn inductionLimit(g: *const Graph, loop: *const Loop, access: *const Step) ?u32 {
        const bound = g.inductionBound(loop, .{ .access = access }) orelse return null;
        const limit = g.sources.items[bound.id].fixedIndex() orelse return null;
        return if (bound.inclusive) limit else std.math.sub(u32, limit, 1) catch null;
    }

    const Bound = struct { id: Id, inclusive: bool };

    // For a decreasing sequence the seed supplies the maximum. It
    // must ultimately resolve to a nonnegative integer or the matched
    // array length. A prior length - k with k > 0 is strictly below it.
    fn descendingLimit(g: *const Graph, loop: *const Loop, input: Id, updated: bool) Bound {
        if (g.sources.items[input] == .spill) {
            var at = g.steps.items[loop.start].prev;
            while (at != none) : (at = g.steps.items[at].prev) {
                const s = &g.steps.items[at];
                if (s.op == .header) break;
                if (s.result != input) continue;
                if (s.op != .arithmetic or s.op.arithmetic != .sub) break;
                const amount = g.sources.items[s.y].fixedIndex() orelse break;
                if (amount > 0) return .{ .id = s.x, .inclusive = false };
                break;
            }
        }
        return .{ .id = input, .inclusive = !updated };
    }

    // Normalize either operand order and the actual direction of the
    // branch. Both ends of a successful proof have finite integer values.
    fn comparisonBound(cmp: *const Step, outcome: bool, id: Id, upper: bool) ?Bound {
        if (cmp.op != .compare or (cmp.x != id and cmp.y != id)) return null;
        const below = switch (cmp.op.compare) {
            .lt, .le => cmp.x == id,
            .gt, .ge => cmp.y == id,
            else => return null,
        };
        if ((below == outcome) != upper) return null;
        const inclusive = cmp.op.compare == .le or cmp.op.compare == .ge;
        return .{ .id = if (cmp.x == id) cmp.y else cmp.x, .inclusive = inclusive == outcome };
    }

    const BoundUse = union(enum) { access: *const Step, backedge: Id };

    fn inductionBound(g: *const Graph, loop: *const Loop, use: BoundUse) ?Bound {
        const index = switch (use) {
            .access => |access| access.y,
            .backedge => |id| id,
        };
        const carry = for (loop.phi) |p| {
            if (p.result == index or p.next == index) break p;
        } else return null;
        const steps = g.steps.items;
        const update = for (steps[loop.start + 1 .. loop.end]) |*s| {
            if (s.result == carry.next) break s;
        } else return null;
        if (update.op != .arithmetic) return null;
        const down = update.op.arithmetic == .sub;
        if (!down and update.op.arithmetic != .add) return null;
        const delta = if (update.x == carry.result) update.y else if (!down and update.y == carry.result) update.x else return null;
        const stride = g.sources.items[delta].fixedIndex() orelse return null;
        const updated = carry.next == index;
        if (use == .backedge and (down or updated or stride != 1)) return null;
        if (down) {
            if (stride == 0) return null;
        } else {
            // For i = -1 and a[++i] the first key is seed + stride.
            // Check the seed itself for integrality to exclude rounding.
            const seed = g.sources.items[carry.input];
            if (seed != .literal or !seed.literal.isNumber()) return null;
            const x = seed.literal.asNum();
            const first: f64 = if (updated) -@as(f64, @floatFromInt(stride)) else 0;
            if (!(x >= first and x < std.math.maxInt(u32) and @trunc(x) == x)) return null;
        }
        var at = switch (use) {
            .access => |access| access.prev,
            .backedge => steps[loop.end].prev,
        };
        while (at != none and at > loop.start) : (at = steps[at].prev) {
            const step = &steps[at];
            if (step.prev == none) continue;
            const fact = branchFact(step) orelse continue;
            const cmp = &steps[step.prev];
            if (cmp.result != fact.predicate) continue;
            if (!down) return comparisonBound(cmp, fact.outcome, index, true) orelse continue;

            // In while (i--) the nonzero test proves positivity only
            // if no backedge can skip zero. The input itself must be
            // the validated length or integer, with no initial offset.
            if (updated and stride == 1 and cmp.op == .number_truth and cmp.x == carry.result and
                fact.outcome != cmp.invert and g.common(at, loop.end) == at)
                return .{ .id = carry.input, .inclusive = false };

            // Testing i before subtracting k must imply i >= k.
            // Testing the actual key directly requires only i >= 0.
            const before = updated and (cmp.x == carry.result or cmp.y == carry.result);
            const lower = comparisonBound(cmp, fact.outcome, if (before) carry.result else index, false) orelse continue;
            const floor = g.sources.items[lower.id].fixedIndex() orelse continue;
            if (before and floor + @as(u32, @intFromBool(!lower.inclusive)) < stride) continue;
            return g.descendingLimit(loop, carry.input, updated);
        }
        return null;
    }

    // Only a plain field load with a stable layout may move before
    // the loop. It proves the same receiver's tag and a set of possible
    // shapes, even if the value in a different slot changes each trip.
    fn reuseFieldChecks(g: *Graph, field: *Field, input: Id, checks: []const Step) void {
        for (checks) |prior| {
            if (prior.op != .field or g.scheduledSource(prior.x) != input) continue;
            if (field.check_object) {
                field.check_object = false;
                g.guards_removed += 1;
            }
            if (!field.check_shape) break;
            if (field.shapes.covers(prior.op.field.shapes)) {
                field.check_shape = false;
                g.guards_removed += 1;
                break;
            }
        }
    }

    // Reuse layout and GC proofs independently. Checking the receiver
    // cannot stand in for a barrier on the next reference it receives.
    // A preheader can prove that a prior tagged write took its reference
    // path. Either its owner was already dirty or that write enrolled it.
    // Only a dominating store to the exact same owner suffices. There
    // is no intervening collection, even on a successful backedge.
    fn refineStores(g: *Graph, entry: Id, checks: []const Step, body: []Step) !void {
        if (checks.len == 0 or g.writes == 0) return;
        var objects = std.StaticBitSet(max_values).empty;
        for (checks) |s| switch (s.op) {
            .field => objects.set(s.x),
            .property => |p| if (!p.validated) {
                objects.set(s.x);
            },
            else => {},
        };
        var enrolled = std.StaticBitSet(max_values).empty;
        var at = entry;
        while (at != none) : (at = g.steps.items[at].prev) {
            const s = &g.steps.items[at];
            if (s.op == .store and s.op.store.barrier == .maybe and objects.isSet(s.y)) enrolled.set(s.x);
        }
        for (body) |*s| {
            if (s.op != .store) continue;
            const original = s.op.store;
            var field = original.*;
            if ((field.check_object or field.check_shape) and field.inherited == null and field.alternatives.len == 0) {
                const input = g.scheduledSource(s.x);
                if (objects.isSet(input)) g.reuseFieldChecks(&field, input, checks);
            }
            if (field.barrier != .none and (enrolled.isSet(s.x) or g.numericLiteral(s.y))) {
                field.barrier = .none;
                g.guards_removed += 1;
            }
            if (field.check_object == original.check_object and field.check_shape == original.check_shape and
                field.barrier == original.barrier) continue;
            const refined = try g.a.create(Field);
            refined.* = field;
            s.op.store = refined;
        }
    }

    fn numericLiteral(g: *const Graph, id: Id) bool {
        const src = g.sources.items[id];
        return src == .literal and src.literal.isNumber();
    }

    fn currentBinding(cache: *const bc.GlobalCache, realm: *const @import("vm.zig").Realm) bool {
        return cache.realm == @intFromPtr(realm) and cache.epoch == realm.global_epoch and cache.address != 0;
    }

    /// Inspect a weak slot only after checking the realm and environment
    /// version. The generated guard checks both again and compares the
    /// entire binary64 value. A deopt recipe can therefore keep even
    /// signed zero and fractional inputs as the original literal.
    fn bindingNumber(cache: *const bc.GlobalCache, realm: *const @import("vm.zig").Realm) ?V {
        if (!currentBinding(cache, realm)) return null;
        const slot: *const V = @ptrFromInt(cache.address);
        const observed = slot.*;
        return if (observed.isNumber()) observed else null;
    }

    fn specializeBinding(g: *Graph, step: *Step, realm: *const @import("vm.zig").Realm) void {
        const observed = bindingNumber(step.op.global.cache, realm) orelse return;
        g.sources.items[step.result] = .{ .literal = observed };
        g.kinds.items[step.result] = .number;
        step.op.global.expected = observed.bits;
        step.result = undef;
    }

    /// For 0 <= x < 2m and a single-bit mask m, trunc(x) & m is
    /// nonzero exactly on [m,2m). Compare the sign and exponent in one
    /// unsigned operation. A larger exponent, negative sign, tag or NaN
    /// uses the full ToInt32 path. Only a non-number needs to exit.
    fn maskExponent(g: *const Graph, s: Step) u16 {
        if (g.widen_numbers or s.op.arithmetic != .band or !g.numericLiteral(s.y)) return 0;
        const state = s.before orelse return 0;
        const ins = state.code.insts[state.pc];
        if (ins.op != .band or ins.feedback != .word or ins.slot != .mask_exponent) return 0;
        const mask = @import("text.zig").toUint32(g.sources.items[s.y].literal.asNum());
        if (@popCount(mask) != 1) return 0;
        const exponent = 1023 + @as(u16, @ctz(mask));
        if (ins.payload.mask_exponent > exponent) return 0;
        return exponent;
    }

    // Keep a transient ToInt32 result in a machine word through its
    // zero test. Only a direct, final use is eligible. Exit operands,
    // loop copies and other consumers still need the original Number.
    fn fuseWordTests(g: *Graph, last: []Id) void {
        const steps = g.steps.items;
        for (steps, 0..) |*s, i| {
            if (s.op != .arithmetic) continue;
            const op = s.op.arithmetic;
            switch (op) {
                .band, .bor, .bxor, .bnot, .shl, .shr, .ushr => {},
                else => continue,
            }
            // Every boxed non-number reaches the exceptional lane of
            // ToInt32. Sink adjacent input checks into those conversions
            // before the word result can clobber either operand. Only
            // combine guards with exactly the same recovery snapshot.
            var j = i;
            while (j > 0) {
                const check = &steps[j - 1];
                if (check.op != .number or (check.x != s.x and check.x != s.y) or check.before == null) break;
                if (s.before != null and s.before != check.before) break;
                s.before = check.before;
                check.* = .{ .op = .elided, .prev = check.prev };
                j -= 1;
            }
            if (s.before != null) keepRecipe(last, s.before, @intCast(i + 1));
            if (i + 1 == steps.len or last[s.result] != i + 2) continue;
            const test_step = &steps[i + 1];
            if (test_step.before != null) continue;
            const invert = switch (test_step.op) {
                .compare => |cmp| blk: {
                    const other = if (test_step.x == s.result) test_step.y else if (test_step.y == s.result) test_step.x else continue;
                    const src = g.sources.items[other];
                    if (src != .literal or !src.literal.isNumber() or src.literal.asNum() != 0) continue;
                    break :blk switch (cmp) {
                        .eq, .strict_eq => false,
                        .ne, .strict_ne => true,
                        else => continue,
                    };
                },
                .number_truth => if (test_step.x == s.result) !test_step.invert else continue,
                else => continue,
            };
            test_step.op = .{ .word_test = op };
            test_step.mask_exponent = g.maskExponent(s.*);
            test_step.invert = invert;
            test_step.x = s.x;
            test_step.y = s.y;
            const end: Id = @intCast(i + 2);
            test_step.before = s.before;
            keepRecipe(last, s.before, end);
            last[s.x] = @max(last[s.x], end);
            last[s.y] = @max(last[s.y], end);
            s.* = .{ .op = .elided, .prev = s.prev };
            g.word_tests += 1;
        }
    }

    /// A short-circuit expression often returns through an inlined
    /// callee into a branch in its caller. Thread both arms past a
    /// single-use boolean phi. All other joins keep their edge copies.
    fn threadPredicate(g: *Graph, i: usize, last: []const Id) bool {
        const steps = g.steps.items;
        if (i + 2 >= steps.len or steps[i + 1].op != .join or steps[i + 2].op != .edge) return false;
        const join = steps[i + 1].op.join;
        const use = steps[i + 2];
        const dst = use.op.edge;
        if (dst.condition == .always or last[use.x] != i + 3) return false;
        const fall = join.edges;
        const taken = fall.next orelse return false;
        if (fall.condition != .always or taken.next != null or taken.condition == .always) return false;
        var slot: ?usize = null;
        for (join.results, 0..) |id, j| {
            if (id == undef) continue;
            if (slot != null or id != use.x) return false;
            slot = j;
        }
        const j = slot orelse return false;
        if (fall.slots[j] != steps[i].result or taken.slots[j] != taken.predicate) return false;

        // A masked bit and a literal identity on the same value
        // can feed one branch. All input guards, including the wide
        // conversion, precede the infallible identity test.
        const identity = steps[i];
        if (i >= 2 and identity.op == .identity and g.numericLiteral(identity.y) and
            steps[i - 1].op == .edge and steps[i - 1].op.edge == taken and taken.redirected == null)
        {
            const mask = &steps[i - 2];
            const positive = taken.condition == .yes;
            if (mask.op == .word_test and mask.branch == taken and mask.mask_exponent != 0 and
                mask.x == identity.x and g.sources.items[identity.x] == .spill and
                positive == mask.invert and positive != identity.invert)
            {
                // Both sides reduce to equality. A set bit supplies
                // true, otherwise compare the original tagged input.
                mask.z = identity.y;
                mask.branch = dst;
                mask.invert = identity.invert;
                steps[i - 1].op = .elided;
                steps[i].op = .elided;
                steps[i + 1].op = .elided;
                g.branches_fused += 1;
                g.branches_threaded += 1;
                return true;
            }
        }
        steps[i].branch = dst;
        join.results[j] = undef;
        if (taken.condition == dst.condition) {
            // Both jumps target the caller's successor. Resolve the
            // earlier one when that block's edge copies are emitted.
            std.debug.assert(dst.redirected == null);
            dst.redirected = taken;
            steps[i + 1].op = .elided;
        }
        // For opposite senses the earlier edge lands immediately
        // after this comparison at the original, now empty join.
        g.branches_fused += 1;
        g.branches_threaded += 1;
        return true;
    }

    // A projected conditional often selects a constructor argument or
    // a default. Keep its unboxed predicate in flags if no other consumer
    // (including an exit recipe) needs the intermediate boolean.
    fn fuseNumberSelects(g: *Graph, last: []Id) void {
        const steps = g.steps.items;
        for (steps[0 .. steps.len - 1], 0..) |*s, i| {
            if ((s.op != .number_truth and s.op != .identity) or last[s.result] != i + 2 or s.branch != null) continue;
            const use = &steps[i + 1];
            if (use.op != .select or use.x != s.result or use.y == s.result or use.z == s.result) continue;
            if (s.op == .identity) {
                const key = g.sources.items[s.y];
                if (key != .literal or !key.literal.isNumber()) continue;
                use.op = .{ .literal_select = key.literal };
            } else use.op = .number_select;
            use.x = s.x;
            if (s.invert) std.mem.swap(Id, &use.y, &use.z);
            last[s.x] = @max(last[s.x], @as(Id, @intCast(i + 2)));
            s.* = .{ .op = .elided, .prev = s.prev };
        }
    }

    // A nonzero, non-NaN binary64 constant has exactly one encoding
    // equal to it. Raw equality also rejects any tagged value. Abstract
    // equality retains both number guards, so this never skips coercion.
    // Run after hoisting, when some globals have become exact literals.
    fn literalEquality(g: *const Graph, s: *Step) void {
        const invert = switch (s.op.compare) {
            .eq, .strict_eq => false,
            .ne, .strict_ne => true,
            else => return,
        };
        for ([_]Id{ s.y, s.x }, [_]Id{ s.x, s.y }) |id, other| {
            if (!g.numericLiteral(id)) continue;
            const n = g.sources.items[id].literal.asNum();
            if (n == 0 or std.math.isNan(n)) continue;
            s.op = .identity;
            s.invert = invert;
            s.x = other;
            s.y = id;
            return;
        }
    }

    // Reject anything that can publish an identity. After field forwarding
    // the only remaining uses may be prototype checks and bailout recipes.
    // The same scan accounts for helpers, merged paths and loop aliases.
    fn elideConstructors(g: *Graph) !void {
        if (g.tier_controls) return;
        const steps = g.steps.items;
        for (steps) |s| {
            if (s.op == .construct and s.result != g.result and s.result != g.construction_receiver) break;
        } else return;
        var concrete: [max_values]Id = @splat(0);
        var last: [max_values]Id = @splat(0);
        concrete[g.result] = 1;
        concrete[g.construction_receiver] = 1;
        concrete[undef] = 1;
        for (g.aliases.items) |alias| {
            concrete[alias.source] = 1;
            concrete[alias.id] = 1;
        }
        for (steps, 0..) |*s, i| {
            const end: Id = @intCast(i + 1);
            // A chain restarts from its unchanged input registers.
            if (g.next_pc == bc.none) keepRecipe(&last, s.before, end);
            if (s.op == .property) last[s.x] = end else concrete[s.x] = 1;
            // A previous constructor's prototype is only a shortcut.
            if (s.op != .construct) concrete[s.y] = 1;
            concrete[s.z] = 1;
            s.keepInputs(&concrete, 1);
            switch (s.op) {
                .join => |join| {
                    var edge: ?*Edge = join.edges;
                    while (edge) |e| : (edge = e.next) {
                        for (e.slots, join.results) |id, result| if (result != undef) {
                            concrete[id] = 1;
                        };
                    }
                },
                .header, .back => |loop| for (loop.phi) |phi| {
                    concrete[phi.input] = 1;
                    concrete[phi.next] = 1;
                },
                else => {},
            }
        }
        // Work backwards so we can cross a later constructor only
        // after proving it needs no allocation. Replacing a snapshot
        // may extend the lifetime of an earlier virtual receiver.
        var elided = std.StaticBitSet(max_values).empty;
        var i = steps.len;
        while (i != 0) {
            i -= 1;
            const s = &steps[i];
            if (s.op != .construct) continue;
            const alloc = s.op.construct;
            if (concrete[s.result] != 0 or s.before == null or s.alternate != null or
                alloc.program != .instance or alloc.literal != null or alloc.parents.items.len != 0) continue;
            const end = @max(i + 1, last[s.result]);
            const uses = steps[i + 1 .. end];
            alloc.prototype_guard = g.canReplay(s, uses) orelse continue;
            keepRecipe(&last, s.before, @intCast(end));
            elided.set(s.result);
            alloc.fields = &.{};
            for (uses) |*use| {
                if (use.before != null) use.before = s.before;
                if (use.op == .property and use.x == s.result) {
                    const p = try g.a.create(Property);
                    p.* = use.op.property.*;
                    p.validated = true;
                    use.op = .{ .property = p };
                }
            }
        }
        // priorInstance proved the same checks on a dominating new.
        // A virtual predecessor leaves its prototype in the result slot.
        for (steps) |*s| if (s.op == .construct) {
            const alloc = s.op.construct;
            alloc.prior_is_prototype = elided.isSet(s.y);
            if (alloc.check_at != none) {
                // A zero-trip miss resumes at loop entry. Keep dynamic
                // counters at the original call and any additional
                // inherited-slot guard inside the loop.
                const check = &steps[alloc.check_at];
                if (alloc.prototype_guard == 0) {
                    check.* = .{ .op = s.op, .x = s.x, .result = s.result, .before = check.before };
                    s.* = .{ .op = .{ .verified_constructor = alloc.program.instance.forwarded != null }, .prev = s.prev };
                    g.hoisted += 1;
                } else {
                    check.before = null;
                    alloc.check_at = none;
                }
            }
        };
    }

    // A failed guard can replay the original new with its already evaluated
    // operands until the first effect or control split. A real allocation
    // can be the final use because it can fail only before publication.
    // A virtual one only checks its constructor and prototype.
    fn canReplay(g: *const Graph, s: *const Step, uses: []const Step) ?u32 {
        var revision: u32 = 0;
        for (uses, 0..) |*use, i| {
            if (use.alternate != null) return null;
            switch (use.op) {
                .construct => |alloc| if (i + 1 != uses.len and alloc.prototype_guard == null) return null,
                .property => |p| {
                    if (use.x != s.result) continue;
                    // The verifier proves exactly which own fields would
                    // be created. A live prototype revision then guards
                    // an inherited slot without a receiver shape check.
                    // An already validated read can follow an earlier
                    // guard of this same prototype, but cannot lead it.
                    if (use.result == undef or use.y != undef or use.before == null or
                        (p.validated and g.next_pc == bc.none and revision == 0) or p.shape_dispatch or p.alternatives.len != 0 or
                        p.path.layout == null or p.path.next != null or p.path.address == 0 or
                        p.path.depth != 1 or p.path.links[0] == 0 or
                        s.op.construct.initialField(p.key) != null) return null;
                    if (g.method) |m| if (m.property == p) return null;
                    if (revision != 0 and revision != p.path.links[0]) return null;
                    revision = p.path.links[0];
                },
                else => if (!use.replayable()) return null,
            }
        }
        return revision;
    }

    pub fn keepRecipe(last: []Id, saved: ?*const recovery.State, end: Id) void {
        var state = saved;
        while (state) |frame| : (state = frame.parent) {
            for (frame.slots) |binding| last[binding.id] = @max(last[binding.id], end);
            for (frame.invocation) |id| last[id] = @max(last[id], end);
        }
    }

    // A diamond whose arms each read one already validated field
    // and feed exactly one phi. Both loads are ordinary data reads.
    const FieldChoice = struct {
        const width = 6;
        predicate: Id,
        fall: Step,
        taken: Step,
        output: Id,

        fn match(steps: []const Step) ?FieldChoice {
            if (steps.len < width or steps[0].op != .edge or steps[1].op != .field or
                steps[2].op != .edge or steps[3].op != .join or
                steps[4].op != .field or steps[5].op != .join) return null;
            const test_edge = steps[0].op.edge;
            if (test_edge.condition == .always or test_edge.predicate == undef or
                steps[3].op.join.edges != test_edge or test_edge.next != null) return null;
            const jump = steps[2].op.edge;
            const join = steps[5].op.join;
            if (jump.condition != .always or join.edges.condition != .always or
                join.edges.next != jump or jump.next != null) return null;
            const a = steps[1];
            const b = steps[4];
            if (a.x != b.x or a.result == undef or b.result == undef or !plain(a.op.field) or
                !plain(b.op.field) or a.op.field.entry.shape != b.op.field.entry.shape) return null;
            var output: Id = undef;
            for (join.results, 0..) |id, i| {
                if (id == undef) continue;
                if (output != undef or jump.slots[i] != a.result or join.edges.slots[i] != b.result) return null;
                output = id;
            }
            if (output == undef) return null;
            return .{ .predicate = test_edge.predicate, .fall = a, .taken = b, .output = output };
        }

        fn plain(field: *const Field) bool {
            return field.directSlot() and !field.check_backing and field.entry.embedded() != null and
                field.shapes.n == 1 and field.shapes.ids[0] == field.entry.shape;
        }

        fn opposite(first: FieldChoice, second: FieldChoice) bool {
            const a = first.fall.op.field.entry;
            const b = second.taken.op.field.entry;
            return first.predicate == second.predicate and first.fall.x == second.fall.x and
                a.shape == b.shape and a.offset == b.offset and first.taken.op.field.entry.offset == second.fall.op.field.entry.offset;
        }
    };

    // Two inlined calls can use one condition to choose opposite
    // roles for the same fields. Read both fields on the first pair
    // of edges. Keep any intervening lookup and target check, including
    // its original recovery state. Only infallible loads move up.
    fn combineFieldChoices(g: *Graph, original: []const Step) error{OutOfMemory}!void {
        if (g.tier_controls or g.fields < 4) return;
        const width = FieldChoice.width;
        var i: usize = 0;
        while (i + 2 * width <= g.steps.items.len) : (i += 1) {
            const first = FieldChoice.match(g.steps.items[i..]) orelse continue;
            var next = i + width;
            while (next < g.steps.items.len) : (next += 1) {
                const part = &g.steps.items[next];
                if (part.alternate != null or (part.op != .property and part.op != .target)) break;
            }
            const other = FieldChoice.match(g.steps.items[next..]) orelse continue;
            if (g.steps.items[i].op.edge.condition != g.steps.items[next].op.edge.condition or !first.opposite(other)) continue;

            // Pinning follows the original dominator links. Detach
            // the schedule if loop motion did not already do so.
            if (g.loops != 0 and g.steps.items.ptr == original.ptr)
                g.steps = .fromOwnedSlice(try g.a.dupe(Step, original));
            const steps = g.steps.items;
            const join = steps[i + width - 1].op.join;
            const ids = try g.a.create([3][2]Id);
            ids.* = .{ .{ first.output, other.output }, .{ first.fall.result, other.fall.result }, .{ first.taken.result, other.taken.result } };
            join.results = &ids[0];
            join.edges.next.?.slots = &ids[1];
            join.edges.slots = &ids[2];

            // Insert the two reads before the unconditional jump and
            // the final join, reusing the space of the second diamond.
            std.mem.copyBackwards(Step, steps[i + width + 1 .. next + 2], steps[i + width - 1 .. next]);
            std.mem.copyBackwards(Step, steps[i + 3 .. i + width], steps[i + 2 .. i + width - 1]);
            steps[i + 2] = .{ .op = other.fall.op, .x = first.fall.x, .result = other.fall.result, .prev = first.fall.prev };
            steps[i + width] = .{ .op = other.taken.op, .x = first.taken.x, .result = other.taken.result, .prev = first.taken.prev };
            for (steps[next + 2 .. next + width]) |*s| s.* = .{ .op = .elided, .prev = s.prev };
            g.branches_fused += 1;
            i = next + width - 1;
        }
    }

    // Compute a pure predicate at its conditional jump. This can
    // avoid building and spilling a JS boolean on paths that do not
    // reach that test. Leave number checks and exits at their original
    // PCs. Every operand remains live until the last branch which uses it.
    noinline fn delayComparisons(g: *Graph) void {
        const steps = g.steps.items;
        if (steps.len < 4 or g.loops == 0) return;
        for (steps) |s| {
            if (s.op == .compare and s.branch == null and s.result != undef) break;
        } else return;
        var needed: [max_values]Id = @splat(0);
        var origin: [max_values]Id = @splat(0);
        var count: [max_values]u8 = @splat(0);
        needed[undef] = 1;
        needed[g.result] = 1;
        needed[g.construction_receiver] = 1;
        for (g.aliases.items) |alias| {
            needed[alias.id] = 1;
            needed[alias.source] = 1;
        }
        var region: usize = 0;
        for (steps, 0..) |s, i| {
            const movable = s.op == .compare and s.branch == null and s.result != undef and
                s.before == null and s.alternate == null and s.insertion == null and s.backing == null and
                !s.at_cursor and !s.word_input and s.z == undef and s.x != undef and s.y != undef and
                g.sources.items[s.x] != .global and g.sources.items[s.y] != .global;
            if (movable) {
                if (origin[s.result] != 0) needed[s.result] = 1;
                origin[s.result] = @intCast(i + 1);
            }
            const producer = origin[s.x];
            if (s.op == .edge and producer > region and s.op.edge.condition != .always and
                s.op.edge.primitive == null and s.op.edge.redirected == null and
                s.before == null and s.alternate == null and s.insertion == null and
                s.result == undef and s.y == undef and s.z == undef and i >= producer and i - producer <= 48)
            {
                count[s.x] +|= 1;
            } else needed[s.x] = 1;
            needed[s.y] = 1;
            needed[s.z] = 1;
            s.keepInputs(&needed, 1);
            keepRecipe(&needed, s.before, 1);
            switch (s.op) {
                .join => |join| {
                    var cursor: ?*Edge = join.edges;
                    while (cursor) |e| : (cursor = e.next) {
                        // edgeCopies can synthesize the branch outcome.
                        // All other join inputs need an actual value.
                        for (e.slots, join.results) |source_id, result| if (result != undef and source_id != e.predicate) {
                            needed[source_id] = 1;
                        };
                    }
                },
                .header, .back => |loop| {
                    region = i + 1;
                    for (loop.phi) |c| {
                        needed[c.input] = 1;
                        needed[c.next] = 1;
                        needed[c.result] = 1;
                    }
                },
                .alternate => region = i + 1,
                else => {},
            }
        }
        for (steps, 0..) |*s, i| {
            if (s.op != .edge or needed[s.x] != 0 or count[s.x] == 0 or count[s.x] > 2) continue;
            const id = s.x;
            const producer = &steps[origin[id] - 1];
            std.debug.assert(producer.result == id and producer.branch == null);
            const edge = s.op.edge;
            std.debug.assert(edge.condition != .always);
            // An adjacent branch can already consume flags. Keep its
            // instruction pair for switch and short-circuit recognition.
            if (count[id] == 1 and origin[id] == i) continue;

            const prev = s.prev;
            s.* = .{ .op = producer.op, .x = producer.x, .y = producer.y, .prev = prev, .invert = producer.invert, .branch = edge };
            count[id] -= 1;
            if (count[id] == 0) producer.* = .{ .op = .elided, .prev = producer.prev };
            g.branches_fused += 1;
        }
    }

    /// Linear scan over the generated order. A frame recipe uses its
    /// operands for as long as any guard can refer to it, including guards
    /// in deeper calls. Guards run before the result overwrites its slot.
    fn allocate(g: *Graph) void {
        var last: [max_values]Id = @splat(0);
        var defined: [max_values]Id = @splat(0);
        var persistent = std.StaticBitSet(max_values).empty;
        var helpers: [loop_nodes]Id = undefined;
        var calls: usize = 0;
        var last_backedge: Id = 0;
        for (g.steps.items, 0..) |s, i| {
            // Closing a loop can prove a type that was unknown when
            // this check was emitted. Do this after scheduling, before
            // keeping the guard's otherwise dead recovery operands.
            if ((s.op == .number and g.kinds.items[s.x] == .number) or
                (s.op == .string and g.kinds.items[s.x] == .string))
            {
                g.steps.items[i] = .{ .op = .elided, .prev = s.prev };
                g.guards_removed += 1;
                continue;
            }
            if (s.op == .compare) g.literalEquality(&g.steps.items[i]);
            // A checked conversion plus an unsigned length comparison
            // rejects every non-number (all tags are NaN encodings).
            // Fuse only adjacent guards with the same recovery state.
            // Insertion helpers and accesses with a hoisted bounds
            // check still require their independent numeric proof.
            if (s.integral_key and !s.checked and g.sources.items[s.y].fixedIndex() == null) g.guards_removed += 1;
            if (i != 0 and (s.op == .element or s.op == .put_element or s.op == .view) and !s.checked and s.insertion == null) {
                const prior = &g.steps.items[i - 1];
                if (prior.op == .number and prior.x == s.y and prior.before == s.before) {
                    prior.* = .{ .op = .elided, .prev = prior.prev };
                    g.guards_removed += 1;
                }
            }
            const end: Id = @intCast(i + 1);
            if (s.result != undef) defined[s.result] = end;
            switch (s.op) {
                .construct, .new_literal, .enumeration, .copy_record, .descriptor_store, .memo, .dense_sum, .reduction, .concat, .join_read, .resize, .membership, .builtin_op, .replace_literal, .array_method, .metadata, .numeric_call, .transition => {
                    if ((s.op != .resize or s.op.resize != .pop_pushed) and !s.directEnumeration() and
                        !(s.op == .construct and s.op.construct.reusePrototype()))
                    {
                        helpers[calls] = end;
                        calls += 1;
                    }
                },
                else => {},
            }
            const arm: ReadArm = switch (s.op) {
                .field, .store => |p| .{ .field = p },
                .property => |p| .{ .property = p },
                .primitive => |p| p.object,
                .wide => |p| p.object,
                else => .absent,
            };
            g.guards_removed += arm.sharedChecks();
            last[s.x] = end;
            last[s.y] = end;
            last[s.z] = end;
            s.keepInputs(&last, end);
            keepRecipe(&last, s.before, end);
            if (s.op == .edge) s.op.edge.jump_end = end;
            if (s.branch) |edge| edge.jump_end = end;
            if (s.op == .header) {
                s.op.header.start = end - 1;
                for (s.op.header.phi) |c| {
                    defined[c.result] = end;
                    last[c.input] = end + 1;
                }
            }
            if (s.op == .back) {
                last_backedge = end;
                const loop = s.op.back;
                for (loop.phi) |c| {
                    last[c.next] = end;
                    last[c.result] = end + 1;
                }
                var invariants = std.StaticBitSet(max_values).empty;
                // Each invariant used by the body is still needed on the
                // next iteration, even when its final static use precedes
                // a temporary that could otherwise reuse the same slot.
                for (last[0..g.sources.items.len], 0..) |*use, id| if (defined[id] <= loop.start and use.* > loop.start) {
                    if (defined[id] != 0) invariants.set(id);
                    use.* = end + 1;
                };
                // Once invariants alone can occupy every register, keep
                // them in persistent slots. Leave volatile registers for
                // values computed and consumed on each trip, including
                // the loop phis. This does not shorten a recovery range.
                if (invariants.count() >= registers) persistent.setUnion(invariants);
            }
            if (s.op == .join) {
                // An explicit jump goes directly to its parallel copies.
                // Its operands need no registers in the skipped arms.
                // Keep full ranges across backedges so the invariant
                // pass above sees every value needed on the next trip.
                const join = s.op.join;
                for (join.results) |id| if (id != undef) {
                    defined[id] = end;
                };
                var edge: ?*Edge = join.edges;
                while (edge) |e| : (edge = e.next) {
                    if (e.condition == .always and e.jump_end != 0) e.copy_at = end;
                    for (e.slots, join.results) |input, result| {
                        // The taken edge already determines its boolean
                        // predicate. Copy that constant at the join.
                        if (result == undef or input == e.predicate) continue;
                        const use = if (e.jump_end > last_backedge) e.jump_end else end;
                        last[input] = @max(last[input], use);
                    }
                }
            }
        }
        last[g.result] = @intCast(g.steps.items.len + 2);
        g.fuseWordTests(&last);
        g.fuseNumberSelects(&last);
        for (g.aliases.items) |alias| {
            last[alias.source] = @max(last[alias.source], last[alias.id]);
        }
        var free: [max_values]Id = @splat(0);
        var upcoming: usize = 0;
        for (g.steps.items, 0..) |s, i| {
            const now: Id = @intCast(i + 1);
            // Leaf operations may call a non-reentrant helper. Save
            // only temporaries needed beyond it, including exit recipes
            // and invariants that remain live across the backedge.
            switch (s.op) {
                .type_is, .typeof, .strict, .checked_eq, .numeric_call, .test_value, .memo, .dense_sum, .reduction, .construct, .new_literal, .enumeration, .copy_record, .descriptor_store, .concat, .join_read, .resize, .put_element, .transition, .membership, .builtin_op, .replace_literal, .array_method, .metadata, .wide, .keyed => {
                    // Fallible calls read their operands and reconstruct
                    // the current instruction from the same spill area.
                    const stop = switch (s.op) {
                        .memo, .dense_sum, .reduction, .construct, .new_literal, .enumeration, .copy_record, .descriptor_store, .concat, .join_read, .resize, .put_element, .transition, .membership, .builtin_op, .replace_literal, .array_method, .metadata, .wide, .checked_eq, .keyed => now,
                        else => now + 1,
                    };
                    for (free[0..registers], 0..) |end, slot| if (end >= stop) {
                        g.steps.items[i].live_regs |= @as(u16, 1) << @intCast(slot);
                    };
                },
                else => {},
            }
            if (s.branch != null and s.result == undef) continue;
            // A single-use condition can branch on flags. Count recipes,
            // phi inputs and loop-carried copies before dropping its slot.
            if (s.op == .compare or s.op == .number_truth or s.op == .word_test or s.op == .identity or s.op == .strict or s.op == .checked_eq or s.op == .type_is or s.op == .test_value) {
                if (last[s.result] == now + 1 and g.threadPredicate(i, &last)) continue;
                if (last[s.result] == now + 1 and i + 1 < g.steps.items.len) {
                    const next = g.steps.items[i + 1];
                    if (next.op == .edge and next.x == s.result and next.op.edge.condition != .always) {
                        g.steps.items[i].branch = next.op.edge;
                        g.fuseReceiver(i);
                        g.branches_fused += 1;
                        continue;
                    }
                }
            }
            // A value kept in a volatile SIMD register moves to the
            // stack and back at every helper. Give long intervals a
            // persistent slot and leave registers for shorter uses.
            if (upcoming < calls and helpers[upcoming] == now) upcoming += 1;
            if (s.result != undef) {
                const end = last[s.result];
                const spill = persistent.isSet(s.result) or (upcoming < calls and helpers[upcoming] <= end);
                g.assign(&free, s.result, now, end, spill);
            }
            if (s.op == .header) {
                for (s.op.header.phi) |c| g.assign(&free, c.result, now, last[c.result], false);
            }
            if (s.op == .join) g.assignJoin(s.op.join, &free, now, &last);
        }
        for (g.aliases.items) |alias| {
            g.sources.items[alias.id] = g.sources.items[alias.source];
        }
    }

    // The backend writes the join results in slot order on every
    // edge. Coalesce an input with its output only when that write is
    // its final possible use across *all* predecessors. A value needed
    // by a later recipe or an enclosing loop also keeps its own slot.
    fn assignJoin(g: *Graph, join: *const Join, free: *[max_values]Id, now: Id, last: []const Id) void {
        var final_copy: [max_values]Id = undefined;
        for (join.results, 0..) |id, i| {
            if (id == undef) continue;
            var next: ?*const Edge = join.edges;
            while (next) |edge| : (next = edge.next) {
                const src = edge.slots[i];
                if (src == edge.predicate) continue;
                const source = g.sources.items[g.scheduledSource(src)];
                if (source == .spill) {
                    // Sibling arms can now reuse a slot before this
                    // join. Reserve every incoming slot again until
                    // its last read in the parallel copy sequence.
                    free[source.spill] = @max(free[source.spill], now);
                    final_copy[source.spill] = id;
                }
            }
        }
        for (join.results, 0..) |id, i| {
            if (id == undef) continue;
            const end = @max(now + 1, last[id]);
            var next: ?*const Edge = join.edges;
            while (next) |edge| : (next = edge.next) {
                const src = edge.slots[i];
                if (src == edge.predicate) continue;
                const source = g.sources.items[g.scheduledSource(src)];
                if (source != .spill) continue;
                const slot = source.spill;
                if (free[slot] != now or final_copy[slot] != id) continue;
                g.sources.items[id].spill = slot;
                free[slot] = end;
                break;
            } else g.assign(free, id, now - 1, end, false);
        }
    }

    /// For x != null followed immediately by x.key, the comparison
    /// and the access can share the tag check. Nullish values still
    /// branch. Other primitives exit at the read with its exact recipe.
    fn fuseReceiver(g: *Graph, i: usize) void {
        const test_op = &g.steps.items[i];
        if (test_op.op != .test_value or i + 2 >= g.steps.items.len) return;
        const kind = test_op.op.test_value;
        if (kind != .nullish and kind != .loosely_null) return;
        if ((test_op.branch.?.condition == .yes) == test_op.invert) return;
        const read = &g.steps.items[i + 2];
        if (read.x != test_op.x) return;
        const realm = switch (read.op) {
            .field => |p| if (p.check_object and p.inherited == null and p.alternatives.len == 0) false else return,
            .property => |p| if (p.check_object and !p.validated and p.alternatives.len == 0) p.check_realm else return,
            else => return,
        };
        // There are no intervening instructions or alternative entries.
        // The read's live slots already cover this earlier exit point.
        test_op.op = .{ .receiver_test = .{ .loose = kind == .loosely_null, .realm = realm } };
        test_op.before = read.before;
        read.prepared = true;
        g.guards_removed += 1;
    }

    fn assign(g: *Graph, free: *[max_values]Id, id: Id, now: Id, end: Id, spill: bool) void {
        var slot: Id = if (spill and g.slots < max_slots) registers else 0;
        while (free[slot] > now) slot += 1;
        g.sources.items[id].spill = slot;
        g.slots = @max(g.slots, slot + 1);
        free[slot] = end;
    }

    pub fn statistics(g: *const Graph) recovery.Statistics {
        return .{ .sites = 1, .calls = g.calls, .depth = g.depth, .loads_removed = g.loads_removed, .guards_removed = g.guards_removed, .bounds_removed = g.bounds_removed, .branches_fused = g.branches_fused, .branches_threaded = g.branches_threaded, .word_tests = g.word_tests, .expressions_removed = g.expressions_removed, .hoisted = g.hoisted, .carried = g.carried };
    }

    // Spend more on a chain of frequently called, single-target
    // functions. A trained dispatch may use one more frame but cannot
    // split after entering the deeper single-target chain.
    fn trainedChain(g: *const Graph) bool {
        return g.alternates == 0 and g.root.heat >= 16;
    }

    fn workLimit(g: *const Graph) usize {
        if (g.steps.capacity == loop_nodes) return loop_work;
        if (g.alternates != 0) return dispatch_work;
        return if (g.trainedChain()) trained_work else max_work;
    }

    fn eligible(g: *const Graph, code: *const bc.Code) bool {
        // Bound the cost of building wide recovery states when a body
        // can recursively open many nested regions. Short wrappers and
        // large leaf decisions still use the ordinary instruction budget.
        if (code.regs > recovery.max_regs and code.call_sites > 4) return false;
        return code.activated and code.owner == g.owner and code.regs <= recovery.max_frame and
            code.tiering.request == .normal and (code.kind == .function or code.kind == .method or code.kind == .arrow) and
            !code.eval_mode and !code.generator and !code.async_fn and std.mem.findScalar(bool, code.boxed, true) == null;
    }

    fn build(g: *Graph, site: bc.Inst, forwarded: ?bc.Inst) Error!void {
        _ = try g.literal(V.undef);
        const callee = try g.initialInput(site.b);
        const self = if (site.c == bc.none) undef else try g.initialInput(site.c);
        var args: [recovery.max_regs]Id = undefined;
        for (args[0..site.e], 0..) |*arg, i| arg.* = try g.initialInput(site.d + @as(Index, @intCast(i)));
        if (site.op == .construct) {
            if (construction.resumable(site) and !construction.composed(site, null)) {
                if (!g.eligible(g.root)) return error.Unsupported;
                const returned = try g.enter(site, callee, undef, args[0..site.e], null, 1, false);
                const receiver = g.construction_receiver;
                if (receiver == undef) return error.Unsupported;
                // Use a known object return as-is and substitute the
                // receiver for known primitive results, including undefined.
                g.result = switch (g.known(returned)) {
                    .object => returned,
                    .number, .string, .boolean => receiver,
                    .unknown => switch (g.sources.items[returned]) {
                        .literal => |v| if (v.isObject()) returned else receiver,
                        else => return error.Unsupported,
                    },
                    .empty => return error.Unsupported,
                };
                return;
            }
            // Compact the input register numbers. The actual sources
            // still refer to the original caller's registers.
            var root = Frame{ .code = site.callTarget().?, .pc = g.pc, .parent = null, .callee = callee, .projection = true };
            root.slots[0] = callee;
            @memcpy(root.slots[1..][0..site.e], args[0..site.e]);
            var local = site;
            local.b = 0;
            local.d = 1;
            g.result = try g.construct(&root, local, 0);
            return;
        }
        if (forwarded) |call| {
            // Neither entry guard has effects. A miss runs the original
            // call with its unshifted receiver and argument vector.
            try g.guardCallee(.{ .op = .{ .builtin = call.builtinCall().revision }, .x = try g.initialInput(call.b) });
            g.calls += 1;
        }
        g.result = try g.enter(site, callee, self, args[0..site.e], null, if (forwarded != null) 2 else 1, forwarded != null);
        // The forwarding builtin consumes stack depth but contributes no
        // JS body. Keep leaf selection consistent for direct and forwarded
        // calls, especially captured elements with fixed-value feedback.
        const body_calls = g.calls - @as(u16, @intFromBool(forwarded != null));
        // A single global typed access has a cheaper guarded direct
        // address in the callee, backed by a buffer detach dependency.
        if (body_calls == 1 and g.elements == 1 and g.fields == 0 and g.guards_removed == 0) {
            var global: Id = none;
            for (g.steps.items) |s| {
                if (s.op == .global) global = s.result;
                if (s.op == .view and s.x == global) return error.Unsupported;
            }
        }
        // A pure forwarding wrapper already recognizes a short-circuit
        // mask predicate and branches on integer flags with no temporary
        // doubles. Prefer that lowering until we can fuse the same idiom.
        if (body_calls == 2 and g.writes == 0 and g.elements == 0 and g.fields != 0) {
            const body = site.callTarget().?.insts;
            for (body) |ins| switch (ins.op) {
                .declare_local, .argument, .init_local, .move, .read_local, .read_up, .constant => {},
                .call => {
                    if (numeric.Plan.function(ins)) |p| {
                        if (@import("jit_predicate.zig").analyze(&p) != null) return error.Unsupported;
                    }
                    break;
                },
                else => break,
            };
        }
        // The callee already fuses a typed load into a field store.
        // Preserve its signed-word speculation and widening feedback
        // unless this region also eliminates other calls or accesses.
        if (body_calls == 1 and g.elements == 1 and g.fields == 1 and g.writes == 1) {
            for (g.steps.items) |step| {
                if (step.op != .store) continue;
                const pc = step.before.?.pc;
                const body = step.before.?.code.insts;
                if (pc != 0 and body[pc - 1].op == .get and body[pc - 1].indexed != .dense and
                    body[pc - 1].a == body[pc].c) return error.Unsupported;
            }
        }
        // Short leaves can be cheaper than entering a second frame even
        // without a redundant guard. For a single indexed return keep the
        // callee's specialized path for dynamic keys, typed views and
        // stable captured slots. A constant index on a caller input does
        // not need that machinery and often sees a different array per call.
        if (body_calls == 1 and g.writes == 0 and g.loads_removed == 0 and g.guards_removed == 0) {
            // A lone concatenation without a reusable proof still calls
            // a helper. Keep the callee's own integer and boxed-string
            // specializations, including its conversion feedback.
            for (g.steps.items) |step| {
                if (step.op == .concat and step.result == g.result) return error.Unsupported;
            }
            if (g.elements == 0 and g.steps.items.len > 12 and !g.recursive_exit) return error.Unsupported;
            if (g.elements == 1 and g.fields == 0) {
                if (g.steps.items.len > 12) return error.Unsupported;
                for (g.steps.items) |step| {
                    if (step.op == .element and g.sources.items[step.x] == .input and g.sources.items[step.y] == .literal)
                        return;
                }
                return error.Unsupported;
            }
        }
    }

    // Some factories create a record with placeholders, then set every
    // field in order. Finish the allocation at the last write, before
    // building the caller. Later reads can then use the final values.
    fn finishResult(g: *Graph, result: Id) Error!void {
        const steps = g.steps.items;
        if (g.tier_controls or result == g.construction_receiver or steps.len == 0 or
            g.cursor != steps.len - 1) return;
        const end = steps.len - 1;
        if (steps[end].op != .store or steps[end].x != result) return;
        var i = end;
        while (i > 0) {
            i -= 1;
            const step = steps[i];
            if (step.result == result) break;
            if (step.op != .store and step.op != .field and step.op != .number and
                step.op != .arithmetic and step.op != .elided) return;
        }
        const initial = steps[i];
        if (initial.op != .construct or initial.result != result or initial.alternate != null or initial.before == null) return;
        const alloc = initial.op.construct;
        if (alloc.program != .instance or alloc.parents.items.len != 0 or alloc.literal != null) return;
        const p = &alloc.program.instance;
        if (p.count < 2 or p.count > shapes.inline_count or p.count != alloc.fields.len) return;
        var fields: [shapes.inline_count]Id = undefined;
        var n: usize = 0;
        for (steps[i + 1 ..]) |use| {
            if (use.branch != null or use.alternate != null or use.y == result or use.z == result) return;
            switch (use.op) {
                .field, .number, .arithmetic, .elided => if (use.x == result) return,
                .store => |field| {
                    if (use.x != result or n == p.count or g.kinds.items[use.y] != .number or
                        !std.mem.eql(u8, field.key, p.names[n])) return;
                    fields[n] = use.y;
                    n += 1;
                },
                else => return,
            }
        }
        if (n != p.count) return;
        alloc.fields = try g.a.dupe(Id, fields[0..n]);
        p.numbers = (@as(u8, 1) << @intCast(n)) - 1;
        // The constructor still checks the real prototype and field
        // permissions. Any earlier guard miss must run the original new
        // before a getter or a coercion can observe the receiver.
        for (steps[i..end]) |*step| {
            if (step.op == .construct or step.op == .store) {
                step.* = .{ .op = .elided, .prev = step.prev };
            } else if (step.before != null) step.before = initial.before;
        }
        const prev = steps[end].prev;
        steps[end] = initial;
        steps[end].prev = prev;
    }

    fn finalConstructor(g: *const Graph) ?usize {
        const steps = g.steps.items;
        if (steps.len == 0) return null;
        const last = steps[steps.len - 1];
        return if (last.op == .construct and last.result == g.result) steps.len - 1 else null;
    }

    const Consumer = @import("jit_consumer.zig");

    fn nextCall(g: *const Graph, caller: *const bc.Code, site: bc.Inst, locals: LocalFacts) ?Consumer {
        if (site.op != .call or site.tail or site.evalScope() != null or g.tier_controls or g.reflect_arguments or g.partial_site != null or
            g.loops != 0 or g.steps.items.len == 0 or caller.owner != g.owner or caller.insts[g.pc].extra_targets != 0 or
            caller.regs > recovery.max_frame or caller.insts.len > max_work) return null;
        if (g.finalConstructor() == null) return null;
        return Consumer.after(caller, g.pc, 0, locals);
    }

    fn chainInput(g: *Graph, consumer: Consumer, reg: Index) Error!Id {
        if (reg == bc.none) return undef;
        if (consumer.forwarded & live.bit(reg) != 0) return g.result;
        if (consumer.load) |arg| if (arg.dest == reg) return g.initialInput(arg.source);
        return g.initialInput(reg);
    }

    // Inline at most two consecutive consumers into the same graph. A
    // method load on a fresh receiver must be justified by the constructor's
    // live prototype revision. The ordinary field forwarding pass then
    // supplies the arguments without publishing an intermediate object.
    fn followLocals(g: *Graph, caller: *const bc.Code, end: Index, facts: live.Analysis) Error!void {
        const prior = g.finalConstructor() orelse return error.Unsupported;
        var f = Frame{ .code = @constCast(caller), .parent = g.steps.items[prior].before orelse return error.Unsupported, .callee = undef, .needed = facts.slots, .projection = true };
        for (f.slots[0..caller.regs], 0..) |*slot, r| slot.* = try g.initialInput(@intCast(r));
        f.slots[caller.insts[g.next_pc - 1].a] = g.result;
        for (caller.insts[g.next_pc .. end + 1], g.next_pc..) |ins, pc| {
            f.pc = @intCast(pc);
            f.saved = null;
            switch (ins.op) {
                .constant => f.slots[ins.a] = try g.literal(caller.constants[ins.b]),
                .read_local, .move, .write_local => f.slots[ins.a] = f.slots[ins.b],
                .read_global => f.slots[ins.a] = try g.readGlobal(&f, ins),
                .get => g.named(&f, ins, 1) catch |err| switch (err) {
                    error.OutOfMemory => return error.OutOfMemory,
                    else => return error.Unsupported,
                },
                .call => {
                    const target = ins.callTarget() orelse return error.Unsupported;
                    if (!g.eligible(target)) return error.Unsupported;
                    const receiver = if (ins.c == bc.none) undef else f.slots[ins.c];
                    f.slots[ins.a] = try g.enter(ins, f.slots[ins.b], receiver, f.slots[ins.d .. ins.d + ins.e], null, 1, false);
                },
                else => unreachable,
            }
        }
        if (g.loops != 0 or g.partial_site != null) return error.Unsupported;
        g.next_pc = end + 1;
        g.result = f.slots[caller.insts[end].a];
    }
    fn followCalls(g: *Graph, caller: *const bc.Code, first: Consumer, locals: LocalFacts, extend: bool) Error!void {
        const original = g.finalConstructor() orelse return error.Unsupported;
        var consumer = first;
        var prior = original;
        for (0..2) |i| {
            const call = caller.insts[consumer.pc];
            if (!g.eligible(call.callTarget().?)) return error.Unsupported;
            const callee = if (consumer.method) |read| blk: {
                const key = caller.constants[read.e - 1];
                if (!key.isString()) return error.Unsupported;
                const cache = read.cache() orelse return error.Unsupported;
                const path = try g.property(g.result, key, cache, false);
                break :blk try g.define(.{ .op = .{ .property = path }, .x = g.result, .before = g.steps.items[prior].before }, .unknown);
            } else try g.initialInput(call.b);
            const receiver = try g.chainInput(consumer, call.c);
            var args: [recovery.max_regs]Id = undefined;
            for (args[0..call.e], call.d..) |*arg, reg| arg.* = try g.chainInput(consumer, @intCast(reg));
            g.result = try g.enter(call, callee, receiver, args[0..call.e], null, 1, false);
            g.next_pc = consumer.pc + 1;
            prior = g.finalConstructor() orelse break;
            if (i == 1) break;
            consumer = Consumer.after(caller, consumer.pc, consumer.written, locals) orelse break;
        }
        // The final call writes the only externally visible register.
        const facts = try live.analyze(g.a, caller, false);
        const result = caller.insts[consumer.pc].a;
        if (consumer.written & ~live.bit(result) & facts.slots.get(g.next_pc) != 0) return error.Unsupported;

        if (extend and g.finalConstructor() != null) if (Consumer.throughLocals(caller, g.next_pc, locals, facts.slots, 112)) |end| {
            try g.followLocals(caller, end, facts);
        };

        // Every failing guard reruns the first call. Exclude effects,
        // callbacks, loops, and all allocations except the final result.
        for (g.steps.items) |s| {
            if (s.alternate != null) return error.Unsupported;
            switch (s.op) {
                .property, .construct, .edge, .join, .exit => {},
                else => if (!s.replayable()) return error.Unsupported,
            }
        }
        try g.elideConstructors();
        if (g.steps.items[original].op.construct.prototype_guard == null) return error.Unsupported;
        for (g.steps.items, 0..) |*s, i| {
            if (s.op == .construct and s.op.construct.prototype_guard == null) {
                if (i + 1 != g.steps.items.len or s.result != g.result or s.before == null) return error.Unsupported;
            } else s.before = null;
        }
    }

    fn value(g: *Graph, source: recovery.Source, kind: Kind) Error!Id {
        const id = g.sources.items.len;
        if (id >= max_values) return error.Unsupported;
        g.sources.appendAssumeCapacity(source);
        g.kinds.appendAssumeCapacity(kind);
        return @intCast(id);
    }

    fn initialInput(g: *Graph, reg: Index) Error!Id {
        for (g.sources.items, 0..) |s, i| if (s == .input and s.input == reg) return @intCast(i);
        return g.value(.{ .input = reg }, .unknown);
    }

    fn literal(g: *Graph, v: V) Error!Id {
        for (g.sources.items, 0..) |s, i| if (s == .literal and s.literal.is(v)) return @intCast(i);
        const kind: Kind = if (v.isNumber()) .number else if (v.isBool()) .boolean else if (v.isString()) .string else if (v.is(V.empty)) .empty else .unknown;
        return g.value(.{ .literal = v }, kind);
    }

    fn append(g: *Graph, step: Step) Error!void {
        if (g.steps.items.len >= g.steps.capacity) return error.Unsupported;
        const s = g.steps.addOneAssumeCapacity();
        s.* = step;
        s.prev = g.cursor;
        g.cursor = @intCast(g.steps.items.len - 1);
    }

    // Number guards and callee checks are independent steps and still
    // run before this lookup. Only reuse the pure result, in operand
    // order, through actual dominators. A phi on a backedge has a new
    // ID. Stop at the loop header to avoid extending an input lifetime
    // across the whole loop just to save one arithmetic operation.
    fn expression(g: *const Graph, step: *const Step) ?Id {
        if (step.before != null and step.op != .reduction) return null;
        switch (step.op) {
            .arithmetic, .compare, .math, .numeric_call, .reduction, .test_value, .identity, .number_truth => {},
            else => return null,
        }
        var cursor = g.cursor;
        for (0..48) |_| {
            if (cursor == none) break;
            const prev = &g.steps.items[cursor];
            cursor = prev.prev;
            if (prev.op == .header) break;
            if (prev.x != step.x or prev.y != step.y or (prev.before != null and step.op != .reduction)) continue;
            const same = switch (step.op) {
                .arithmetic => |op| prev.op == .arithmetic and prev.op.arithmetic == op,
                .compare => |op| prev.op == .compare and prev.op.compare == op,
                .math => |op| prev.op == .math and prev.op.math == op,
                .numeric_call => |target| prev.op == .numeric_call and prev.op.numeric_call == target,
                // Once the checks have succeeded the reduction is a pure
                // function of these three numeric operands. Both calls
                // still guard their actual target identities.
                .reduction => |plan| prev.op == .reduction and prev.z == step.z and prev.op.reduction.code == plan.code,
                // Immutable operands keep their tag, truth value and
                // identity through stores. A dominated branch can use
                // the first predicate's edge directly, across calls.
                .test_value => |kind| prev.op == .test_value and prev.op.test_value == kind and prev.invert == step.invert,
                .identity => prev.op == .identity and prev.invert == step.invert,
                .number_truth => prev.op == .number_truth and prev.invert == step.invert,
                else => unreachable,
            };
            if (same) return prev.result;
        }
        return null;
    }

    fn define(g: *Graph, step: Step, kind: Kind) Error!Id {
        if (g.expression(&step)) |id| {
            g.expressions_removed += 1;
            return id;
        }
        var s = step;
        s.result = try g.value(.{ .spill = 0 }, kind);
        try g.append(s);
        return s.result;
    }

    // The cursor follows only dominating checks. A receiver proof is
    // attached to its SSA value, never to a mutable bytecode register.
    fn known(g: *const Graph, id: Id) Kind {
        return g.knownAt(g.cursor, id);
    }

    fn knownAt(g: *const Graph, cursor: Id, id: Id) Kind {
        const kind = g.kinds.items[id];
        if (kind != .unknown) return kind;
        var at = cursor;
        while (at != none) : (at = g.steps.items[at].prev) {
            const s = &g.steps.items[at];
            // A result's definition bounds all proofs that can mention
            // this SSA value. Earlier checks concern different names.
            if (s.result == id and id != undef) break;
            if (s.x != id) continue;
            switch (s.op) {
                .number => return .number,
                .string => return .string,
                .primitive => |p| if (p.object == .absent) return Primitive.inferred(p.cache.kind),
                .wide => |p| if (p.primitive == null) return .object,
                .object, .reference, .target, .builtin, .field, .store, .descriptor_store, .property, .keyed, .put_keyed, .element, .put_element, .resize, .view, .metadata => return .object,
                else => {},
            }
        }
        return .unknown;
    }

    // The callee is an SSA value, not a mutable binding or a feedback
    // slot. No successful step can run JS, replace its code, switch
    // realms or alter tier controls. Follow only the dominator chain.
    fn calleeProof(g: *const Graph, cursor: Id, callee: Id) ?*const Step {
        var at = cursor;
        while (at != none) : (at = g.steps.items[at].prev) {
            const prior = &g.steps.items[at];
            if (prior.result == callee and callee != undef) break;
            if (prior.x == callee and (prior.op == .target or prior.op == .builtin)) return prior;
        }
        return null;
    }

    fn guardCallee(g: *Graph, check: Step) Error!void {
        if (g.calleeProof(g.cursor, check.x)) |prior| {
            const proven = switch (check.op) {
                .target => |code| prior.op == .target and prior.op.target == code,
                .builtin => |rev| prior.op == .builtin and prior.op.builtin == rev,
                else => unreachable,
            };
            if (proven) {
                g.guards_removed += 1;
                return g.append(.{ .op = .verified_call });
            }
        }
        return g.append(check);
    }

    // Keep the callee's integer-plus-string specialization. The shared
    // matcher proves that no skipped temporary escapes. Exclude entries
    // into the middle, including the one possible loop backedge.
    fn projectJoin(g: *Graph, f: *Frame, depth: u8, incoming: []const ?*Edge, natural: ?*const Loop) Error!bool {
        const plan = @import("jit_join_read.zig").Program.match(f.code, f.pc) orelse return false;
        for (incoming[f.pc + 1 .. plan.next()]) |target| if (target != null) return false;
        if (natural) |loop| if (loop.head > f.pc and loop.head < plan.next()) return false;
        const ops = f.code.insts[f.pc..];
        const add = ops[0];
        const result = try g.define(.{
            .op = .{ .join_read = plan },
            .x = f.slots[add.b],
            .y = f.slots[add.c],
            .before = try f.save(g.a),
        }, if (plan.method == 0) .number else .unknown);
        if (plan.method != 0) {
            // A re-trained method can be codePointAt, which may return
            // undefined. Validate the actual target on every execution.
            g.depth = @max(g.depth, depth + 1);
            g.calls += 1;
        }
        if (plan.copy != 0) {
            const copy = ops[plan.copy];
            if (g.known(f.slots[copy.b]) == .empty) return error.Unsupported;
            f.slots[copy.a] = f.slots[copy.b];
        }
        f.slots[ops[plan.span].a] = result;
        f.pc += plan.span;
        return true;
    }

    fn guardString(g: *Graph, f: *Frame, id: Id) Error!void {
        switch (g.known(id)) {
            .string => if (g.sources.items[id] != .literal) {
                g.guards_removed += 1;
            },
            .unknown => {
                if (g.sources.items[id] == .literal) return error.Unsupported;
                try g.append(.{ .op = .string, .x = id, .before = try f.save(g.a) });
            },
            else => return error.Unsupported,
        }
    }

    fn number(g: *Graph, f: *Frame, id: Id) Error!void {
        if (g.known(id) == .number) return;
        if (g.sources.items[id] == .literal or g.known(id) != .unknown) return error.Unsupported;
        try g.append(.{ .op = .number, .x = id, .before = try f.checkpoint(g.a) });
    }

    fn priorShapes(g: *const Graph, id: Id) Shapes {
        var budget: u8 = 16;
        return g.shapesAt(g.cursor, id, &budget);
    }

    // These facts apply only after the independent object test. A
    // literal null or undefined arm cannot reach the slot access.
    // All other incoming values need a proof valid on their own edge,
    // including the effects of any aliasing layout change on that arm.
    fn joinedShapes(g: *const Graph, join: *const Join, slot: usize, budget: *u8) Shapes {
        var result: Shapes = .{};
        var next: ?*const Edge = join.edges;
        while (next) |edge| : (next = edge.next) {
            if (budget.* == 0) return .{};
            budget.* -= 1;
            const input = edge.slots[slot];
            const src = g.sources.items[input];
            if (src == .literal and src.literal.nullish()) continue;
            const arm = g.shapesAt(edge.cursor, input, budget);
            if (arm.n == 0) return .{};
            for (arm.ids[0..arm.n]) |shape| {
                if (result.permits(shape)) continue;
                if (result.n == result.ids.len) return .{};
                result.ids[result.n] = shape;
                result.n += 1;
            }
        }
        return result;
    }

    fn shapesAt(g: *const Graph, cursor: Id, id: Id, budget: *u8) Shapes {
        var at = cursor;
        while (at != none) : (at = g.steps.items[at].prev) {
            const s = &g.steps.items[at];
            if (s.op == .join and id >= s.op.join.first) {
                const join = s.op.join;
                if (std.mem.findScalar(Id, join.results, id)) |slot|
                    return g.joinedShapes(join, slot, budget);
            }
            if (s.changesLayout()) return .{};
            if (s.op == .new_literal and s.result == id and s.z != undef)
                return .{ .ids = .{ shapes.array, 0, 0, 0 }, .n = 1 };
            if (s.result == id and id != undef) break;
            if (s.x != id) continue;
            switch (s.op) {
                .field, .store => |p| return if (p.inherited == null) p.shapes else .{},
                .property => |p| return p.shapes,
                .element, .put_element, .resize => return .{ .ids = .{ shapes.array, 0, 0, 0 }, .n = 1 },
                else => {},
            }
        }
        return .{};
    }

    /// A successful store supplies its own value across a layout
    /// transition. Another receiver can alias this one, so a store to the
    /// same property on a different value kills the available load.
    fn forward(g: *Graph, cursor: Id, base: Id, key: []const u8, candidate: ?*?*Join) ?Id {
        var at = cursor;
        while (at != none) : (at = g.steps.items[at].prev) {
            const s = &g.steps.items[at];
            if (s.result == base and base != undef and s.op != .new_literal and s.op != .construct) break;
            switch (s.op) {
                .header => |h| if (h.affects(g.steps.items, key)) return null,
                .put_keyed => return null,
                .store_global => |slot| if (std.mem.eql(u8, key, slot.name)) return null,
                .put_element => if (@import("objects.zig").arrayIndex(key) != null) return null,
                .view => |v| if (v.write and @import("objects.zig").arrayIndex(key) != null) return null,
                .resize => if (std.mem.eql(u8, key, "length") or @import("objects.zig").arrayIndex(key) != null) return null,
                .array_method => |method| if (method.mutates() and (std.mem.eql(u8, key, "length") or @import("objects.zig").arrayIndex(key) != null)) return null,
                .join => |j| {
                    if (j.effects.affects(key) or (base >= j.first and std.mem.findScalar(Id, j.results, base) != null)) {
                        if (candidate) |out| out.* = j;
                        return null;
                    }
                    // Prefer a directly dominating read to a new phi.
                    if (candidate) |out| if (out.* == null and j.edges.next != null) {
                        out.* = j;
                    };
                },
                .descriptor_store => |t| if (std.mem.eql(u8, t.key.bytes(), key)) {
                    return if (s.x == base) s.y else null;
                },
                .transition => |t| {
                    if (t.key.is(V.empty)) return null;
                    if (std.mem.eql(u8, t.key.bytes(), key)) return if (s.x == base) s.y else null;
                },
                .store => |p| if (std.mem.eql(u8, p.key, key)) {
                    return if (s.x == base) s.y else null;
                },
                .construct => |alloc| if (s.result == base) return alloc.initialField(key),
                .new_literal => |inputs| if (s.result == base) {
                    const state = s.before.?;
                    const site = state.code.insts[state.pc];
                    if (site.op == .array) return if (std.mem.eql(u8, key, "length")) s.z else null;
                    // A deferred field's operand can be a placeholder.
                    if (site.slot == .literal_store) return null;
                    if (inputs.len != 0) {
                        for (state.code.tables().literals[site.d].names, inputs) |name, value_id| {
                            if (std.mem.eql(u8, key, name)) return value_id;
                        }
                    }
                    return null;
                },
                .same_receiver => {
                    const read = g.steps.items[s.prev];
                    if (read.x == base and read.op == .field and std.mem.eql(u8, read.op.field.key, key)) return s.y;
                },
                .field => |p| if (s.x == base and std.mem.eql(u8, p.key, key)) return s.result,
                .primitive => |p| if (s.x == base and std.mem.eql(u8, p.key, key)) return s.result,
                .wide => |p| if (s.x == base and std.mem.eql(u8, p.key, key)) return s.result,
                .property => |p| if (s.x == base and std.mem.eql(u8, p.key, key)) return s.result,
                else => {},
            }
        }
        return null;
    }

    // A closure and capture index identify a cell. Two different
    // closures (including siblings with different code) can share it.
    // A write through any other pair invalidates the available value.
    fn priorCapture(g: *const Graph, callee: Id, index: Index) ?Id {
        var at = g.cursor;
        while (at != none) : (at = g.steps.items[at].prev) {
            const s = g.steps.items[at];
            switch (s.op) {
                .header => |loop| if (!loop.closed or loop.effects.captures) return null,
                .join => |join| if (join.effects.captures) return null,
                .store_capture => |slot| return if (s.x == callee and slot == index) s.y else null,
                .captured => |slot| if (s.x == callee and slot == index) return s.result,
                else => {},
            }
        }
        return null;
    }

    fn existingGlobal(g: *Graph, name: []const u8) ?Id {
        var at = g.cursor;
        while (at != none) : (at = g.steps.items[at].prev) {
            const s = g.steps.items[at];
            switch (s.op) {
                .header => |h| if (h.affects(g.steps.items, name)) return null,
                .join => |j| if (j.effects.affects(name)) return null,
                .put_keyed => return null,
                .store_global => |slot| if (std.mem.eql(u8, name, slot.name)) {
                    g.guards_removed += 1;
                    g.loads_removed += 1;
                    return s.x;
                },
                .store => |p| if (std.mem.eql(u8, name, p.key)) return null,
                .descriptor_store => |t| if (std.mem.eql(u8, name, t.key.bytes())) return null,
                .transition => |t| if (t.key.is(V.empty) or std.mem.eql(u8, name, t.key.bytes())) return null,
                .global => |binding| {
                    if (!std.mem.eql(u8, name, binding.name)) continue;
                    g.guards_removed += 1;
                    g.loads_removed += 1;
                    return s.result;
                },
                else => {},
            }
        }
        return null;
    }

    fn readGlobal(g: *Graph, f: *Frame, ins: bc.Inst) Error!Id {
        if (ins.c != bc.none) return error.Unsupported;
        const name = f.code.keys[ins.b];
        if (g.existingGlobal(name)) |id| return id;
        const cache = &f.code.globals[ins.b];
        if (cache.epoch == 0) return error.Unsupported;
        return g.define(.{ .op = .{ .global = .{ .cache = cache, .name = name } }, .before = try f.checkpoint(g.a) }, .unknown);
    }

    fn storeGlobal(g: *Graph, f: *Frame, ins: bc.Inst) Error!void {
        // Only an observed assignment to a simple resolved name. A
        // dynamic environment, a saved resolution flag or an unchanged
        // write specialization keeps the original callee.
        if (ins.c != 0 or ins.d != 0 or ins.feedback != .generic) return error.Unsupported;
        // With explicit tier controls the writer's optimization status
        // is observable, including after deoptimization and retraining.
        // Let those calls keep collecting their own entry feedback.
        if (g.tier_controls) return error.Unsupported;
        const value_id = f.slots[ins.b];
        if (g.known(value_id) == .empty) return error.Unsupported;
        const cache = &f.code.globals[ins.a];
        if (cache.write_epoch == 0) return error.Unsupported;
        try g.append(.{
            .op = .{ .store_global = .{ .cache = cache, .name = f.code.keys[ins.a] } },
            .x = value_id,
            .before = try f.save(g.a),
        });
        g.writes += 1;
    }

    fn provesRealm(g: *const Graph, base: Id) bool {
        var at = g.cursor;
        while (at != none) : (at = g.steps.items[at].prev) {
            const step = &g.steps.items[at];
            if (step.result == base and base != undef) break;
            if (step.x != base) continue;
            switch (step.op) {
                .property, .target, .builtin => return true,
                else => {},
            }
        }
        return false;
    }

    fn provenOffset(g: *const Graph, base: Id, shape: u32, key: []const u8) ?u32 {
        var at = g.cursor;
        while (at != none) : (at = g.steps.items[at].prev) {
            const step = &g.steps.items[at];
            if (step.result == base and base != undef) break;
            if (step.x != base or step.op != .property) continue;
            const p = step.op.property;
            const options = if (p.alternatives.len > 0) p.alternatives else &[_]paths.Path{p.path};
            for (options) |path| {
                const layout = path.layout orelse continue;
                if (layout.id != shape or layout.external) continue;
                const index = layout.find(key) orelse return null;
                return @intCast(index * @sizeOf(V));
            }
        }
        return null;
    }

    // A previous access proved one of its complete paths. Require a
    // matching prefix for EVERY successful arm before narrowing the next
    // lookup. Keep the actual alternatives for subsequent shape proofs,
    // even when all of them lead to a single live descriptor.
    fn provenPaths(g: *const Graph, base: Id, choices: []paths.Path) ?usize {
        var at = g.cursor;
        prior: while (at != none) : (at = g.steps.items[at].prev) {
            const s = &g.steps.items[at];
            if (s.result == base and base != undef) break;
            if (s.changesLayout()) return null;
            if (s.x != base or s.op != .property) continue;
            const p = s.op.property;
            const earlier = if (p.alternatives.len == 0) &[_]paths.Path{p.path} else p.alternatives;
            var used = std.StaticBitSet(bc.PropertyCache.ways + 1).empty;
            for (earlier) |proof| {
                for (choices, 0..) |option, i| {
                    if (!pathCovers(proof, option)) continue;
                    used.set(i);
                    break;
                } else continue :prior;
            }
            var count: usize = 0;
            for (choices, 0..) |option, i| {
                if (!used.isSet(i)) continue;
                choices[count] = option;
                count += 1;
            }
            return count;
        }
        return null;
    }

    // Equal shapes may refer to distinct prototypes. A shape-only
    // dispatch is sound only when it selects exactly one slot.
    fn uniqueSlots(choices: []const paths.Path) bool {
        for (choices, 0..) |option, i| {
            for (choices[0..i]) |other| {
                if (option.layout.?.id == other.layout.?.id and option.address != other.address) return false;
            }
        }
        return true;
    }

    fn pathCovers(earlier: paths.Path, later: paths.Path) bool {
        return earlier.layout == later.layout and earlier.own == later.own and earlier.depth >= later.depth and
            std.mem.eql(u32, earlier.links[0..later.depth], later.links[0..later.depth]);
    }

    /// A revision pins descriptor storage, never the value stored there.
    /// Even when a preceding access dominates every link check we reload
    /// the slot for a different key and guard the live callable.
    fn property(g: *Graph, base: Id, key: V, site: *const bc.PropertyCache, check_object: bool) Error!*const Property {
        var choices: [bc.PropertyCache.ways + 1]paths.Path = undefined;
        const prior = g.priorShapes(base);
        var n: usize = 0;
        for (paths.Cache.reads(site, key)) |path| {
            if (path.address == 0 or path.next != null) continue;
            if (path.layout) |layout| if (prior.n != 0 and !layout.external and !prior.permits(layout.id)) continue;
            choices[n] = path;
            n += 1;
        }
        const proto = site.readPrototype().*;
        if (proto.revision != 0 and proto.address != 0 and proto.key == key.bits) {
            const path: paths.Path = if (proto.layout == 0)
                .{ .layout = null, .address = proto.address, .own = proto.revision }
            else blk: {
                var p = paths.Path{ .layout = @ptrFromInt(proto.layout), .depth = 1, .address = proto.address, .descriptor = proto.descriptor };
                p.links[0] = proto.revision;
                break :blk p;
            };
            for (choices[0..n]) |old| {
                if (pathCovers(old, path) and old.address == path.address) break;
            } else {
                choices[n] = path;
                n += 1;
            }
        }
        if (n == 0) return error.Unsupported;
        const proven = g.provenPaths(base, choices[0..n]);
        if (proven) |count| n = count;
        var layouts: Shapes = .{};
        for (choices[0..n]) |p| {
            const layout = p.layout orelse {
                layouts.n = 0;
                break;
            };
            if (layout.external or layouts.n == layouts.ids.len) {
                layouts.n = 0;
                break;
            }
            if (!layouts.permits(layout.id)) {
                layouts.ids[layouts.n] = layout.id;
                layouts.n += 1;
            }
        }
        const p = try g.a.create(Property);
        const reuse = proven != null and for (choices[1..n]) |other| {
            if (other.address != choices[0].address) break false;
        } else true;
        const by_shape = proven != null and !reuse and layouts.n > 1 and uniqueSlots(choices[0..n]);
        const same_shape = n == 1 and layouts.covers(prior);
        const same_realm = g.provesRealm(base);
        if (reuse or same_shape or by_shape) g.guards_removed += 1;
        if (same_realm) g.guards_removed += 1;
        p.* = .{
            .key = key.bytes(),
            .path = choices[0],
            .alternatives = if (n > 1) try g.a.dupe(paths.Path, choices[0..n]) else &.{},
            .check_object = check_object,
            .check_shape = !same_shape,
            .check_realm = !same_realm,
            .validated = reuse,
            .shape_dispatch = by_shape,
            .shapes = layouts,
        };
        return p;
    }

    /// An active loop must have blocked preheader layout proofs, or
    /// the receiver must be fresh on the current trip. Enforce this
    /// through nested bodies and enclosing loops alike.
    fn transition(g: *Graph, site: *const bc.PropertyCache, base: Id, key: V, index: Id, input: Id, before: *const recovery.State, own: ?*const Field) Error!void {
        const cache = site.paths orelse return error.Unsupported;
        const transition_plan = @import("jit_transition.zig");
        std.debug.assert(key.is(V.empty) == (index != undef));
        if (!transition_plan.Plan.accepts(cache, key)) return error.Unsupported;
        var check: transition_plan.Check = .full;
        var stable = !key.is(V.empty) and g.sources.items[base] == .spill;
        var at = g.cursor;
        while (at != none) : (at = g.steps.items[at].prev) {
            const s = g.steps.items[at];
            if (s.op == .header) {
                if (!s.op.header.closed and !s.op.header.may_transition) return error.Unsupported;
                stable = false;
            }
            if (s.result == base and s.op == .construct) {
                if (stable and s.op.construct.program == .instance) check = .path;
                break;
            }
            // Another transition may have changed a prototype through
            // an alias. Only the nearest layout effect is eligible.
            // A mixed arm may have overwritten an own slot on a
            // non-extensible receiver without validating its prototype.
            if (stable and s.op == .transition and s.x == base and s.op.transition.own == null)
                check = transition_plan.Plan.afterAddition(cache, s.op.transition.cache);
            if (s.changesLayout()) stable = false;
        }
        if (check != .full) g.guards_removed += 1;
        if (check == .layout) g.guards_removed += cache.entries[0].depth + 1;
        try g.append(.{
            .op = .{ .transition = .{ .cache = cache, .key = key, .check = check, .own = own } },
            .x = base,
            .y = input,
            .z = index,
            .before = before,
        });
        g.writes += 1;
        g.fields += 1;
    }

    fn readNamed(g: *Graph, base: Id, key: V, site: *const bc.PropertyCache, before: ?*const recovery.State, arm: ReadArm) Error!Id {
        const cache = site.readPrimitive().*;
        const known_base = g.known(base);
        var primitive: ?*const Primitive = null;
        if (cache.kind != .unseen and known_base != .object and (cache.kind == .length or cache.revision != 0)) {
            const p = try g.a.create(Primitive);
            const check = known_base == .unknown or known_base != Primitive.inferred(cache.kind);
            p.* = .{ .key = key.bytes(), .cache = cache, .object = if (check) arm else .absent, .check = check };
            if (!check) g.guards_removed += 1;
            primitive = p;
        }
        // A successful fallback proves no particular shape or path.
        // Reuse the read by name, but keep subsequent layout guards.
        if ((known_base == .object or known_base == .unknown) and
            @import("jit_named.zig").Lookup.useful(site, key))
        {
            const p = try g.a.create(WideRead);
            p.* = .{ .key = key.bytes(), .object = arm, .primitive = primitive };
            return g.define(.{ .op = .{ .wide = p }, .x = base, .before = before }, .unknown);
        }
        if (primitive) |p| {
            const result: Kind = if (cache.kind == .length and p.object == .absent) .number else .unknown;
            return g.define(.{ .op = .{ .primitive = p }, .x = base, .before = before }, result);
        }
        return switch (arm) {
            .absent => error.Unsupported,
            .field => |field| g.define(.{ .op = .{ .field = field }, .x = base, .before = before }, if (field.entry.shape == shapes.array) .number else .unknown),
            .property => |p| g.define(.{ .op = .{ .property = p }, .x = base, .before = before }, .unknown),
        };
    }

    fn viewMetadata(g: *Graph, f: *Frame, base: Id, field: bc.Feedback, depth: u8) Error!Id {
        // No successful SSA instruction can detach or resize a buffer,
        // invoke a JS getter, or change a prototype. Layout transitions
        // may still shadow a getter through an alias.
        var checked = false;
        var at = g.cursor;
        while (at != none) : (at = g.steps.items[at].prev) {
            const step = &g.steps.items[at];
            if (step.op == .header or step.changesLayout()) break;
            if (step.op != .metadata or step.x != base) continue;
            checked = true;
            if (step.op.metadata == field) {
                g.loads_removed += 1;
                g.guards_removed += 1;
                return step.result;
            }
        }
        if (checked) g.guards_removed += 1;
        g.depth = @max(g.depth, depth + 1);
        g.calls += 1;
        g.fields += 1;
        return g.define(.{
            .op = .{ .metadata = field },
            .x = base,
            .checked = checked,
            .before = try f.save(g.a),
        }, if (field == .view_buffer) .object else .number);
    }

    /// Successful steps cannot collect. A new instance stays young and a
    /// receiver already checked for a reference store stays enrolled.
    /// A conditional barrier on a different, unknown value proves neither.
    fn storeBarrier(g: *Graph, base: Id, value_id: Id) Field.Barrier {
        const src = g.sources.items[value_id];
        const kind = g.known(value_id);
        if (kind == .number) return .none;
        if (kind == .boolean or (src == .literal and src.literal.bits <= V.empty.bits)) {
            g.guards_removed += 1;
            return .none;
        }
        var at = g.cursor;
        while (at != none) : (at = g.steps.items[at].prev) {
            const s = g.steps.items[at];
            if ((s.result == base and (s.op == .construct or s.op == .new_literal)) or
                (s.op == .store and s.x == base and (s.op.store.barrier == .reference or s.y == value_id)))
            {
                g.guards_removed += 1;
                return .none;
            }
        }
        return if (kind == .object or kind == .string) .reference else .maybe;
    }

    /// Reuse the caller's dominating proofs only after comparing the
    /// actual field with its live SSA receiver. A mismatch retries the
    /// pure own read, never an earlier effect in either frame.
    fn reuseReceiver(g: *Graph, f: *Frame, slot_id: Id, distance: u8) Error!Id {
        if (distance == 0 or g.widen_numbers or f.projection) return slot_id;
        const read = g.steps.items[g.cursor];
        if (read.op != .field or read.op.field.inherited != null or read.op.field.entry.shape == shapes.array) return slot_id;
        var state = f.parent orelse return slot_id;
        for (1..distance) |_| state = state.parent orelse return slot_id;
        const id = state.value(1);
        if (id == undef or g.known(id) != .object) return slot_id;
        try g.append(.{ .op = .same_receiver, .x = slot_id, .y = id, .before = read.before });
        return id;
    }

    fn named(g: *Graph, f: *Frame, ins: bc.Inst, depth: u8) (Error || error{Disjoint})!void {
        if (ins.e == 0 or ins.d != bc.none) return error.Unsupported;
        const write = ins.op == .set;
        const base = f.slots[if (write) ins.a else ins.b];
        const key = f.code.constants[ins.e - 1];
        if (!key.isString()) return error.Unsupported;
        const name = key.bytes();
        if (!write) if (try g.fieldValue(base, name)) |v| {
            f.slots[ins.a] = v;
            g.loads_removed += 1;
            g.guards_removed += 1;
            return;
        };
        const site = ins.cache() orelse return error.Unsupported;
        if (!write and !f.projection and ins.feedback == .view_method and site.entries[0].shape == 0) {
            const read = try g.a.create(WideRead);
            read.* = .{ .key = name, .object = .absent, .primitive = null };
            f.slots[ins.a] = try g.define(.{ .op = .{ .wide = read }, .x = base, .before = try f.save(g.a) }, .unknown);
            return;
        }
        if (!write and !f.projection and ins.feedback.viewAccessor() and site.entries[0].shape == 0) {
            f.slots[ins.a] = try g.viewMetadata(f, base, ins.feedback, depth);
            return;
        }
        const check_object = g.known(base) != .object;
        const before = try f.checkpoint(g.a);
        if (site.entries[0].shape == 0) {
            if (write and site.paths == null and site.dictionary_hint != 0) {
                try g.append(.{
                    .op = .{ .descriptor_store = .{ .key = key, .hint = site.dictionary_hint } },
                    .x = base,
                    .y = f.slots[ins.c],
                    .before = before orelse return error.Unsupported,
                });
                g.writes += 1;
                g.fields += 1;
                return;
            }
            if (write) return g.transition(site, base, key, undef, f.slots[ins.c], before orelse return error.Unsupported, null);
            const p: ?*const Property = if (site.paths == null and site.readPrototype().revision == 0) null else g.property(base, key, site, check_object) catch |err| switch (err) {
                error.Unsupported => null,
                else => return err,
            };
            f.slots[ins.a] = g.readNamed(base, key, site, before, if (p) |arm| .{ .property = arm } else .absent) catch |err| {
                // An earlier shape check may exclude every trained
                // prototype path on this arm of a polymorphic call.
                // A method can be reassigned, so resume at the read
                // if this arm ever runs. Do not lose earlier stores.
                if (err == error.Unsupported and p == null and before != null and g.alternates != 0) {
                    const prior = g.priorShapes(base);
                    if (prior.n != 0) for (paths.Cache.reads(site, key)) |path| {
                        const layout = path.layout orelse continue;
                        if (path.address != 0 and path.next == null and !layout.external and !prior.permits(layout.id))
                            return error.Disjoint;
                    };
                }
                return err;
            };
        } else {
            const prior = g.priorShapes(base);
            var entries: [bc.PropertyCache.ways]bc.PropertyEntry = undefined;
            var set: Shapes = .{};
            for (site.entries) |other| {
                if (other.shape == 0) break;
                if (prior.n != 0 and !prior.permits(other.shape)) continue;
                if (other.key != key.bits) return error.Unsupported;
                // A constructor family predicts the first slot's type,
                // but its fields are fully tagged. Guard the exact layout
                // and derive the write barrier from the new value only.
                if (write and other.shape == shapes.array) return error.Unsupported;
                if (set.permits(other.shape)) continue;
                entries[set.n] = other;
                set.ids[set.n] = other.shape;
                set.n += 1;
            }
            // Feedback can reach a call site before the callee has
            // exercised every field on every shape. A dominating path
            // already checked the receiver's immutable layout.
            if (!write and name.len != 0 and name[0] < 0xfe and !std.ascii.isDigit(name[0])) {
                for (prior.ids[0..prior.n]) |shape| {
                    if (set.permits(shape)) continue;
                    const offset = g.provenOffset(base, shape, name) orelse continue;
                    entries[set.n] = .{ .key = key.bits, .shape = shape, .offset = offset };
                    set.ids[set.n] = shape;
                    set.n += 1;
                }
            }
            // A single read can alternate between an own slot and a
            // prototype slot, for instance after adding a shadowing
            // field on just one predecessor. Preserve both IC arms.
            const inherited: ?*const Property = if (!write and !set.covers(prior) and
                (site.readPrototype().revision != 0 or site.paths != null))
                g.property(base, key, site, check_object) catch |err| switch (err) {
                    error.Unsupported => null,
                    else => return err,
                }
            else
                null;
            if (set.n == 0) {
                if (write) return g.transition(site, base, key, undef, f.slots[ins.c], before orelse return error.Unsupported, null);
                const property_arm = inherited orelse {
                    // Feedback from another caller can describe an
                    // arm whose field requires an excluded layout.
                    // Never assume that a method stays on its usual
                    // receiver. Exit before the read if it is reached.
                    if (prior.n != 0 and g.alternates != 0 and before != null and
                        site.entries[0].key == key.bits and site.paths == null and site.readPrototype().revision == 0)
                        return error.Disjoint;
                    return error.Unsupported;
                };
                f.slots[ins.a] = try g.readNamed(base, key, site, before, .{ .property = property_arm });
                g.fields += 1;
                return;
            }
            const entry = entries[0];
            var variants = false;
            for (entries[1..set.n]) |other| {
                if ((entry.shape == shapes.array) != (other.shape == shapes.array)) return error.Unsupported;
                if (entry.offset != other.offset or entry.embedded() != other.embedded()) variants = true;
            }

            const check = !set.covers(prior);
            if (!check) g.guards_removed += 1;
            const field = try g.a.create(Field);
            field.* = .{
                .key = name,
                .entry = entry,
                .inherited = if (entry.shape != shapes.array) inherited else null,
                .alternatives = if (variants) try g.a.dupe(bc.PropertyEntry, entries[0..set.n]) else &.{},
                .shapes = if (check) set else prior,
                .check_shape = check,
                .check_object = check_object,
                .barrier = if (write) g.storeBarrier(base, f.slots[ins.c]) else .none,
            };
            if (write) {
                // Keep the compact overwrite path first. A matching
                // transition still has to validate the live prototype
                // chain and extensibility before creating the property.
                if (check and ins.hasTransition() and before != null) {
                    if (g.transition(site, base, key, undef, f.slots[ins.c], before.?, field)) |_| {
                        return;
                    } else |err| switch (err) {
                        error.Unsupported => {},
                        error.OutOfMemory => return error.OutOfMemory,
                    }
                }
                try g.append(.{ .op = .{ .store = field }, .x = base, .y = f.slots[ins.c], .before = before });
                g.writes += 1;
            } else {
                const slot_id = try g.readNamed(base, key, site, before, .{ .field = field });
                f.slots[ins.a] = try g.reuseReceiver(f, slot_id, site.receiver_distance);
            }
        }
        g.fields += 1;
    }

    const KeyProof = struct {
        integral: bool = false,
        limit: ?u32 = null,
        // A bound from an unsigned load is useful when another
        // access has already proved enough space. Avoid hoisting a
        // guard for the full range of an arbitrary typed element.
        hoist: bool = true,
        origin: Id = undef,
        offset: u32 = 0,
    };

    // Only use the defining operation, never sampled values. Every
    // bitwise result is integral. A mask can also prove a nonnegative
    // upper bound, which is stronger than eliminating a fraction test.
    fn indexProof(g: *const Graph, index: Id) KeyProof {
        return g.keyRange(index, g.cursor, 4);
    }

    // Follow one predecessor chain, even through expanded calls.
    // A constant stride and displacement preserve a nonnegative
    // integer range if the complete result fits in a 32-bit word.
    fn keyRange(g: *const Graph, index: Id, cursor: Id, remaining: u8) KeyProof {
        const value_source = g.sources.items[index];
        if (value_source == .literal) return .{ .limit = value_source.fixedIndex() };
        if (value_source != .spill or g.kinds.items[index] != .number) return .{};
        var at = cursor;
        while (at != none) : (at = g.steps.items[at].prev) {
            const s = g.steps.items[at];
            if (s.result != index) continue;
            if (s.op == .view) return switch (s.op.view.kind) {
                .uint8 => .{ .integral = true, .limit = 255, .hoist = false },
                .uint16 => .{ .integral = true, .limit = 65535, .hoist = false },
                .uint32 => .{ .integral = true, .limit = std.math.maxInt(u32), .hoist = false },
                .int8, .int16, .int32 => .{ .integral = true },
                else => .{},
            };
            if (s.op == .field and s.op.field.entry.shape == shapes.array and s.op.field.alternatives.len == 0 and s.op.field.inherited == null)
                return .{ .integral = true };
            if (s.op != .arithmetic) return .{};
            var proof = KeyProof{ .integral = true };
            switch (s.op.arithmetic) {
                .band => {
                    for ([_]Id{ s.y, s.x }) |id| {
                        const mask = g.sources.items[id].fixedIndex() orelse continue;
                        if (mask <= std.math.maxInt(i32)) {
                            proof.limit = mask;
                            break;
                        }
                    }
                },
                .ushr => {
                    const shift = g.sources.items[s.y].fixedIndex() orelse return proof;
                    proof.limit = @as(u32, std.math.maxInt(u32)) >> @truncate(shift);
                },
                .add, .mul, .shl => {
                    const shift = s.op.arithmetic == .shl;
                    // A left shift can wrap into a negative integer. It
                    // loses the range proof while remaining integral.
                    const fallback: KeyProof = .{ .integral = shift };
                    if (remaining == 0) return fallback;
                    const right = g.sources.items[s.y].fixedIndex();
                    if (shift and right == null) return fallback;
                    const constant = right orelse g.sources.items[s.x].fixedIndex() orelse return fallback;
                    const id = if (right != null) s.x else s.y;
                    const input = g.keyRange(id, s.prev, remaining - 1);
                    const high: u64 = input.limit orelse return fallback;
                    const last = switch (s.op.arithmetic) {
                        .add => high + constant,
                        .mul => high * constant,
                        .shl => high << @as(u5, @truncate(constant)),
                        else => unreachable,
                    };
                    if (last > std.math.maxInt(u32) or (shift and last > std.math.maxInt(i32))) return fallback;
                    proof.limit = @intCast(last);
                    proof.hoist = input.hoist;
                    if (s.op.arithmetic == .add) {
                        proof.origin = if (input.origin == undef) id else input.origin;
                        proof.offset = input.offset + constant;
                    }
                },
                .bor, .bxor, .bnot, .shr => {},
                else => return .{},
            }
            return proof;
        }
        return .{};
    }

    // Every successful predecessor of these kinds validates the exact
    // key. The same SSA value remains integral on another receiver.
    fn provesIntegral(s: Step, index: Id) bool {
        return s.y == index and (s.op == .element or s.op == .put_element or s.op == .view);
    }

    fn coversIndex(g: *const Graph, prior: Id, next: Id, proof: KeyProof) bool {
        if (prior == next) return true;
        const low = proof.limit orelse return false;
        if (g.sources.items[prior].fixedIndex()) |high| return low <= high;
        // The previously checked index can be a larger displacement
        // of this same nonnegative SSA value.
        const earlier = g.indexProof(prior);
        return earlier.origin != undef and earlier.origin == (if (proof.origin == undef) next else proof.origin) and earlier.offset >= proof.offset;
    }

    // Only fixed non-shared views carry direct_kind. Successful steps
    // cannot detach a buffer. A write through any view invalidates loaded
    // values across the buffer, even at a different index or element width.
    fn view(g: *Graph, f: *Frame, ins: bc.Inst, base: Id, key: Id, input: Id) Error!Id {
        switch (ins.indexed) {
            .int8, .uint8, .int16, .uint16, .int32, .uint32, .float32, .float64 => {},
            else => return error.Unsupported,
        }
        const write = ins.op == .set;
        var v = View{ .kind = ins.indexed, .write = write, .check_object = g.known(base) != .object, .check_mutable = write };
        var proof = g.indexProof(key);
        var fresh = true;
        var checked = false;
        var at = g.cursor;
        while (at != none) : (at = g.steps.items[at].prev) {
            const s = g.steps.items[at];
            if (provesIntegral(s, key)) proof.integral = true;
            switch (s.op) {
                .header => fresh = false,
                .join => |j| if (j.effects.views) {
                    fresh = false;
                },
                .view => |prior| {
                    if (prior.write) fresh = false;
                    if (base != s.x or prior.kind != v.kind) continue;
                    v.check_kind = false;
                    if (prior.write) v.check_mutable = false;
                    if (!checked and g.coversIndex(s.y, key, proof)) {
                        g.bounds_removed += 1;
                        checked = true;
                    }
                    if (key != s.y) continue;
                    if (fresh and !write) {
                        g.loads_removed += 1;
                        return s.result;
                    }
                    if (!v.check_mutable) break;
                },
                else => {},
            }
        }
        if (!v.check_kind) g.guards_removed += 1;
        try g.number(f, key);
        if (write) try g.number(f, input);
        const s = Step{ .op = .{ .view = v }, .integral_key = proof.integral, .x = base, .y = key, .z = input, .before = try f.save(g.a), .checked = checked };
        g.elements += 1;
        if (!write) return g.define(s, .number);
        try g.append(s);
        g.writes += 1;
        return undef;
    }

    // The literal remains a real allocation. Forward only an own
    // initialized element with an exact integral index. Holes must go
    // through a live prototype lookup and may call user code.
    fn literalElement(g: *Graph, step: Step, index: Id) Error!?Id {
        const k = g.sources.items[index].fixedIndex() orelse return null;
        const state = step.before.?;
        const site = state.code.insts[state.pc];
        if (site.op != .array or k >= site.c) return null;
        if (site.e == 0) {
            const item = state.code.constants[site.b + k];
            if (item.is(V.empty)) return null;
            return try g.literal(item);
        }
        const id = step.op.new_literal[k];
        if (g.kinds.items[id] == .empty) return null;
        return id;
    }

    // Feedback alone cannot prove the iterator has a compact key array.
    // A successful start in the same graph proves that representation and
    // captures the exact holder, even for a null prototype. A loop-carried
    // or merged cursor with no such definition uses the checked helper.
    fn enumHolder(g: *const Graph, cursor: Id) Id {
        var at = g.cursor;
        for (0..128) |_| {
            if (at == none) break;
            const s = &g.steps.items[at];
            if (s.result == cursor) return if (s.op == .enumeration and s.op.enumeration == .start) s.x else undef;
            at = s.prev;
        }
        return undef;
    }

    // A successful compact enumeration yields keys in slot order. Require
    // the actual iterator and the non-done arm for this exact SSA key.
    // A different receiver, a join, a further step or a layout change
    // invalidates the proof. Ordinary stores can change the slot value,
    // so load it at the use, never at the iterator step.
    fn enumerationCursor(g: *const Graph, base: Id, key: Id) ?Id {
        const steps = g.steps.items;
        var at = g.cursor;
        var cursor: Id = undef;
        for (0..64) |_| {
            if (at == none) break;
            const s = &steps[at];
            if (cursor != undef) {
                if (s.result == cursor) {
                    if (s.op == .enumeration and s.op.enumeration == .start and s.x == base) return cursor;
                    return null;
                }
            } else switch (s.op) {
                .header, .join, .transition, .copy_record, .descriptor_store => return null,
                .enumeration => |op| {
                    if (op != .next or s.result != key or at + 1 >= steps.len) return null;
                    const done = &steps[at + 1];
                    if (done.op != .test_value or done.op.test_value != .undef or done.x != key or done.invert) return null;
                    if (g.predicateValue(done.result) orelse true) return null;
                    cursor = s.x;
                },
                else => {},
            }
            at = s.prev;
        }
        return null;
    }

    // A hit in the weak key table proves both an immutable string key
    // and a matching own data slot. A miss must resume at index_key,
    // before a null receiver check or observable ToPropertyKey.
    fn keyed(g: *Graph, f: *Frame, base: Id, key: Id, dictionary: bool, input: ?Id) Error!Id {
        const object = g.known(base);
        if (object != .unknown and object != .object) return error.Unsupported;
        const kind = g.known(key);
        if (kind != .unknown and kind != .string) return error.Unsupported;
        var access = KeyAccess{ .check_object = object == .unknown, .dictionary = dictionary };
        if (input) |input_id| {
            // Native inspection tracks changes at the specific offset.
            // A computed key has no constant offset for that check.
            if (g.tier_controls) return error.Unsupported;
            access.check_barrier = g.storeBarrier(base, input_id) != .none;
            try g.append(.{ .op = .{ .put_keyed = access }, .x = base, .y = key, .z = input_id, .before = try f.save(g.a) });
            if (!access.check_object) g.guards_removed += 1;
            g.writes += 1;
            g.fields += 1;
            return undef;
        }
        // Equal SSA operands identify the same slot. Until we know the
        // name, every possible aliasing field write invalidates the value.
        var at = g.cursor;
        while (at != none) : (at = g.steps.items[at].prev) {
            const prior = g.steps.items[at];
            switch (prior.op) {
                .put_keyed => {
                    if (prior.x != base or prior.y != key) break;
                    g.loads_removed += 1;
                    g.guards_removed += 1;
                    return prior.z;
                },
                .keyed => if (prior.x == base and prior.y == key) {
                    g.loads_removed += 1;
                    g.guards_removed += 1;
                    return prior.result;
                },
                .store, .transition, .descriptor_store, .store_global, .header => break,
                .join => |j| if (j.effects.keys != 0) break,
                else => {},
            }
        }
        if (g.enumerationCursor(base, key)) |cursor| {
            // On a read z carries the proven cursor instead of a store value.
            g.guards_removed += 1;
            g.fields += 1;
            return g.define(.{ .op = .{ .keyed = .{ .dictionary = false, .check_object = false } }, .x = base, .y = key, .z = cursor }, .unknown);
        }
        if (object == .object) g.guards_removed += 1;
        g.fields += 1;
        if (g.absence) |hint| {
            if (hint.at == &f.code.insts[f.pc]) access.absence = hint;
        }
        return g.define(.{ .op = .{ .keyed = access }, .x = base, .y = key, .before = try f.save(g.a) }, .unknown);
    }

    fn element(g: *Graph, f: *Frame, ins: bc.Inst) Error!void {
        if (f.pc + 1 >= f.code.insts.len) return error.Unsupported;
        const use = f.code.insts[f.pc + 1];
        const write = use.op == .set;
        if ((!write and use.op != .get) or use.e != 0 or use.d != bc.none or
            (if (write) use.b != ins.a or use.a != ins.c else use.c != ins.a or use.b != ins.c) or
            ins.a == ins.c) return error.Unsupported;
        const base = f.slots[ins.c];
        const index = f.slots[ins.b];
        if (use.indexed != .dense) {
            const input = if (!write) undef else if (use.c == ins.a) index else f.slots[use.c];
            const result = try g.view(f, use, base, index, input);
            f.slots[ins.a] = index;
            if (!write) f.slots[use.a] = result;
            f.pc += 1;
            return;
        }
        const cache = use.cache() orelse return error.Unsupported;
        if (write and index != undef and use.hasTransition() and cache.array_access == .mixed and !cache.runtime_key and !g.tier_controls) {
            // Keep a read and a corresponding addition in the same region.
            // The earlier read may be on a different branch. This is a
            // profitability hint only. Both operations guard the live key.
            var at = g.steps.items.len;
            while (at != 0) {
                at -= 1;
                const step = &g.steps.items[at];
                if (step.op != .keyed or step.y != index or step.enumeratedRead()) continue;
                if (step.before) |state| {
                    if (state.code == f.code and !step.op.keyed.dictionary and step.op.keyed.absence == null) break;
                }
            } else return error.Unsupported;
            const input = if (use.c == ins.a) index else f.slots[use.c];
            try g.transition(cache, base, V.empty, index, input, try f.save(g.a), null);
            g.steps.items[at].op.keyed.refill = true;
            f.slots[ins.a] = index;
            f.pc += 1;
            return;
        }
        if (cache.runtime_key and (!write or cache.array_access != .dense)) {
            // Only an exact heap string can hit a key table. On a miss
            // resume before ToPropertyKey with the original operands.
            const input = if (!write) null else if (use.c == ins.a) index else f.slots[use.c];
            const result = try g.keyed(f, base, index, cache.dictionary_key, input);
            f.slots[ins.a] = index;
            if (!write) f.slots[use.a] = result;
            f.pc += 1;
            return;
        }
        const prior = g.priorShapes(base);
        const array_proven = prior.n == 1 and prior.ids[0] == shapes.array;
        if (cache.array_access != .dense) {
            // A hot loop may tier up before the trailing fixed read
            // ever runs. Use a dominating shape check or an inlined
            // copy to prove the array type. Keep bounds and hole checks.
            if (write or cache.array_access != .unseen or g.sources.items[index].fixedIndex() == null)
                return error.Unsupported;
            if (!array_proven) {
                var producer = g.cursor;
                while (producer != none) : (producer = g.steps.items[producer].prev) {
                    const step = &g.steps.items[producer];
                    if (step.result != base) continue;
                    if (step.op != .array_method or g.kinds.items[base] != .object) return error.Unsupported;
                    break;
                } else return error.Unsupported;
            }
        }
        // A store through a possible alias kills the value but preserves
        // the bounds proof. A resize, including one on a different edge or
        // a prior loop iteration, may invalidate both.
        var proof = g.indexProof(index);
        const limit = proof.limit;
        var forwardable = true;
        var checked = false;
        var present = false;
        var at = g.cursor;
        while (at != none) : (at = g.steps.items[at].prev) {
            const prev = g.steps.items[at];
            if (provesIntegral(prev, index)) proof.integral = true;
            switch (prev.op) {
                .header, .resize => break,
                .array_method => |method| if (method.mutates()) break,
                .join => |j| {
                    if (j.effects.resize) break;
                    if (j.effects.elements) forwardable = false;
                },
                .new_literal => if (prev.result == base) {
                    if (forwardable and !write) if (try g.literalElement(prev, index)) |item| {
                        f.slots[ins.a] = index;
                        f.slots[use.a] = item;
                        f.pc += 1;
                        g.loads_removed += 1;
                        g.bounds_removed += 1;
                        return;
                    };
                    break;
                },
                .element, .put_element => {
                    if (prev.x == base and !checked and g.coversIndex(prev.y, index, proof)) {
                        g.bounds_removed += 1;
                        checked = true;
                    }
                    if (prev.x == base and prev.y == index) {
                        present = true;
                        if (forwardable and !write) {
                            f.slots[ins.a] = index;
                            f.slots[use.a] = if (prev.op == .element) prev.result else prev.z;
                            f.pc += 1;
                            g.loads_removed += 1;
                            return;
                        }
                        break;
                    }
                    if (prev.op == .put_element) forwardable = false;
                },
                else => {},
            }
        }
        try g.number(f, index);
        const check_object = g.known(base) != .object;
        if (!checked and array_proven) g.guards_removed += 1;
        const dense = Dense{
            .check_object = check_object,
            .minimum = if (proof.hoist and limit != null and limit.? < std.math.maxInt(u16)) @intCast(limit.? + 1) else 0,
        };
        if (write) {
            const input = if (use.c == ins.a) index else f.slots[use.c];
            try g.number(f, input);
            const insertion = if (!present and use.feedback == .missing_store) blk: {
                const edge = try g.a.create(Alternate);
                edge.* = .{};
                break :blk edge;
            } else null;
            try g.append(.{ .op = .{ .put_element = dense }, .x = base, .y = index, .z = input, .before = try f.save(g.a), .checked = checked, .integral_key = proof.integral, .present = present, .array_proven = array_proven, .insertion = insertion });
            g.writes += 1;
            f.slots[ins.a] = index;
        } else {
            const id = try g.define(.{ .op = .{ .element = dense }, .x = base, .y = index, .before = try f.save(g.a), .checked = checked, .integral_key = proof.integral, .present = present, .array_proven = array_proven }, .unknown);
            f.slots[ins.a] = index;
            f.slots[use.a] = id;
        }
        f.pc += 1;
        g.elements += 1;
    }

    fn startLoop(g: *Graph, f: *Frame, loop: *Loop) Error!void {
        // A trained dispatch tree can recur in the loop body. Give
        // that loop space for a second copy without enlarging every
        // graph's initial allocation. Edges identify steps by index.
        if (g.steps.capacity == max_nodes and g.alternates >= 4 and g.root.heat >= 16 and f.code.peak_backedges != 0) {
            var larger: std.ArrayList(Step) = .initBuffer(try g.a.alloc(Step, loop_nodes));
            larger.appendSliceAssumeCapacity(g.steps.items);
            g.steps = larger;
        }
        g.loops += 1;
        loop.entry = try f.save(g.a);
        loop.incoming = @intCast(g.sources.items.len);
        f.saved = null;
        for (loop.phi) |*c| {
            const v = f.slots[c.reg];
            if (g.known(v) == .empty) return error.Unsupported;
            c.input = v;
            c.result = try g.value(.{ .spill = 0 }, .unknown);
            f.slots[c.reg] = c.result;
        }
        try g.append(.{ .op = .{ .header = loop } });
        loop.start = g.cursor;
    }

    fn extraSlot(g: *Graph, slots: []const Id, value_id: Id) Error![]Id {
        const out = try g.a.alloc(Id, slots.len + 1);
        @memcpy(out[0..slots.len], slots);
        out[slots.len] = value_id;
        return out;
    }

    // A join can select either the receiver or the value stored in a
    // field. Ask each incoming edge about its *own* receiver. A missing
    // value or a possible aliasing write on any edge defeats forwarding.
    // Do not recursively split predecessors: the search and parallel
    // copy growth stay bounded even across a wide diamond.
    fn fieldValue(g: *Graph, base: Id, key: []const u8) Error!?Id {
        var candidate: ?*Join = null;
        if (g.forward(g.cursor, base, key, &candidate)) |id| return id;
        const join = candidate orelse return null;
        const receiver = if (base >= join.first) std.mem.findScalar(Id, join.results, base) else null;
        var inputs: [16]Id = undefined;
        var count: usize = 0;
        var e: ?*Edge = join.edges;
        while (e) |edge| : (e = edge.next) {
            if (count == inputs.len) return null;
            const id = if (receiver) |i| edge.slots[i] else base;
            inputs[count] = g.forward(edge.cursor, id, key, null) orelse return null;
            count += 1;
        }
        if (std.mem.allEqual(Id, inputs[0..count], inputs[0])) return inputs[0];
        // Reuse an existing merge of the same values, including an
        // earlier forwarded read. Do not create duplicate copies.
        for (join.results, 0..) |result, slot| {
            if (result == undef) continue;
            e = join.edges;
            for (inputs[0..count]) |input| {
                if (e.?.slots[slot] != input) break;
                e = e.?.next;
            } else return result;
        }

        const result = try g.value(.{ .spill = 0 }, .unknown);
        join.results = try g.extraSlot(join.results, result);
        e = join.edges;
        var kind = g.knownAt(join.edges.cursor, inputs[0]);
        for (inputs[0..count]) |input| {
            const edge = e.?;
            if (kind != .unknown and kind != g.knownAt(edge.cursor, input)) kind = .unknown;
            edge.slots = try g.extraSlot(edge.slots, input);
            e = edge.next;
        }
        g.kinds.items[result] = kind;
        return result;
    }

    /// Promote a repeated data load at the top of the loop to a
    /// loop-carried value. Keep every real store in place, so exits
    /// expose exactly the state produced by completed iterations.
    fn carryFields(g: *Graph, loop: *Loop) Error!void {
        const header = g.steps.items[loop.start];
        var count: usize = 0;
        for (g.steps.items[loop.start + 1 ..]) |*s| {
            if (count == 4) break;
            const field = switch (s.op) {
                .field => |p| p,
                .number, .global, .reference, .test_value, .number_truth => continue,
                else => break,
            };
            if (s.x >= loop.incoming or field.check_object or field.check_shape or
                field.entry.shape == shapes.array or field.alternatives.len != 0) continue;
            const first = g.forward(header.prev, s.x, field.key, null) orelse continue;
            const next = try g.fieldValue(s.x, field.key) orelse continue;
            const phis = try g.a.alloc(Loop.Carry, loop.phi.len + 1);
            @memcpy(phis[0..loop.phi.len], loop.phi);
            phis[loop.phi.len] = .{ .reg = 0, .input = first, .result = s.result, .next = next };
            loop.phi = phis;
            s.* = .{ .op = .elided, .prev = s.prev };
            count += 1;
            g.carried += 1;
            g.loads_removed += 1;
        }
    }

    // A branch, throw or untrained instruction may have cut off every
    // path to the backedge. The loop never repeats in generated code.
    // Keep the header's SSA names in existing recovery recipes and
    // replace its phi assignments with one parallel copy at entry.
    fn finishAcyclic(g: *Graph, loop: *Loop) Error!void {
        if (loop.start == none or loop.closed) return;
        const header = &g.steps.items[loop.start];
        std.debug.assert(header.op == .header and header.op.header == loop);
        const inputs = try g.a.alloc(Id, loop.phi.len);
        const results = try g.a.alloc(Id, loop.phi.len);
        for (loop.phi, inputs, results) |c, *input, *result| {
            input.* = c.input;
            result.* = c.result;
        }
        const edge = try g.a.create(Edge);
        edge.* = .{ .cursor = header.prev, .next = null, .slots = inputs };
        const join = try g.a.create(Join);
        join.* = .{ .edges = edge, .first = loop.incoming, .results = results };
        header.op = .{ .join = join };
        loop.closed = true;
        g.loops -= 1;
    }

    fn closeLoop(g: *Graph, f: *Frame, loop: *Loop) Error!void {
        if (loop.start == none or loop.tail != f.pc) return error.Unsupported;
        for (loop.phi) |*c| {
            c.next = f.slots[c.reg];
            if (g.known(c.next) == .empty) return error.Unsupported;
        }
        try g.carryFields(loop);
        // A guard at the header is redundant by induction if the entry
        // has the same type as every value reaching the latch. A proof
        // on only one branch cannot establish the backedge type.
        const entry = g.steps.items[loop.start].prev;
        for (loop.phi) |c| {
            const kind = g.knownAt(entry, c.input);
            if (kind != .number and kind != .string) continue;
            if (c.next == c.result or g.known(c.next) == kind) g.kinds.items[c.result] = kind;
        }
        for (loop.phi) |*c| {
            if (c.next == c.result) continue;
            // Break cycles such as [x,y] = [y,x] with fresh values. The
            // allocator keeps every destination live through the backedge.
            for (loop.phi) |other| if (c.next == other.result) {
                c.next = try g.define(.{ .op = .copy, .x = c.next }, .unknown);
                break;
            };
        }
        try g.append(.{ .op = .{ .back = loop } });
        loop.end = g.cursor;
        loop.effects = Effects.range(g.steps.items[loop.start + 1 .. loop.end]);
        loop.closed = true;
    }

    fn addEdge(g: *Graph, list: *?*Edge, slots: []const Id) Error!*Edge {
        const e = try g.a.create(Edge);
        e.* = .{ .next = list.*, .slots = try g.a.dupe(Id, slots), .cursor = g.cursor };
        list.* = e;
        return e;
    }

    fn common(g: *const Graph, left: Id, right: Id) Id {
        var x = left;
        var y = right;
        while (x != y) {
            if (x == none or y == none) return none;
            if (x > y) x = g.steps.items[x].prev else y = g.steps.items[y].prev;
        }
        return x;
    }

    fn merge(g: *Graph, edges: *Edge, slots: []Id, required: live.Mask) Error!void {
        const join = try g.a.create(Join);
        join.* = .{ .edges = edges, .first = @intCast(g.sources.items.len), .results = try g.a.alloc(Id, slots.len) };
        @memset(join.results, undef);
        @memcpy(slots, edges.slots);
        g.cursor = edges.cursor;
        var rest = edges.next;
        while (rest) |e| : (rest = e.next) {
            g.cursor = g.common(g.cursor, e.cursor);
            for (slots, e.slots, 0..) |*id, input, i| {
                if (required & live.bit(i) == 0) {
                    id.* = undef;
                    continue;
                }
                if (id.* == input) continue;
                const a = g.kinds.items[id.*];
                const b = g.kinds.items[input];
                if (a == .empty or b == .empty) return error.Unsupported;
                const kind: Kind = if (a == b) a else .unknown;
                if (join.results[i] == undef) {
                    id.* = try g.value(.{ .spill = 0 }, kind);
                    join.results[i] = id.*;
                } else g.kinds.items[id.*] = kind;
            }
        }
        // Definition types can be weaker than the guards that dominate
        // each input. Use an edge proof only if every incoming path
        // agrees, including repeated inputs from distinct edges.
        for (join.results, 0..) |result, slot| {
            if (result == undef or g.kinds.items[result] != .unknown) continue;
            const kind = g.knownAt(edges.cursor, edges.slots[slot]);
            if (kind == .unknown) continue;
            var next = edges.next;
            while (next) |edge| : (next = edge.next) {
                if (g.knownAt(edge.cursor, edge.slots[slot]) != kind) break;
            } else g.kinds.items[result] = kind;
        }
        var incoming: ?*const Edge = edges;
        while (incoming) |e| : (incoming = e.next) {
            var at = e.cursor;
            while (at != g.cursor) : (at = g.steps.items[at].prev) {
                join.effects.include(&g.steps.items[at]);
            }
        }
        try g.append(.{ .op = .{ .join = join } });
    }

    fn truth(g: *Graph, id: Id, invert: bool) Error!Id {
        const kind = g.known(id);
        if (kind == .boolean and !invert) return id;
        // A newly allocated record or array is always detectable. Its
        // truth test need not keep the allocation alive, even if a host
        // supplies an undetectable object as the constructor's prototype.
        if (kind == .object and id != undef) {
            var cursor = g.cursor;
            while (cursor != none) : (cursor = g.steps.items[cursor].prev) {
                const def = g.steps.items[cursor];
                if (def.result != id) continue;
                if (def.op == .construct or def.op == .new_literal) {
                    g.expressions_removed += 1;
                    return g.literal(V.boolean(!invert));
                }
                break;
            }
        }
        return g.define(.{
            .op = if (kind == .number) .number_truth else .{ .test_value = .truthy },
            .x = id,
            .invert = invert,
        }, .boolean);
    }

    fn select(g: *Graph, pred: Id, yes: Id, no: Id) Error!Id {
        if (yes == no) return yes;
        const test_source = g.sources.items[pred];
        if (test_source == .literal and test_source.literal.isBool())
            return if (test_source.literal.is(V.yes)) yes else no;
        const kind = g.known(yes);
        return g.define(.{ .op = .select, .x = pred, .y = yes, .z = no }, if (kind == g.known(no)) kind else .unknown);
    }

    const BranchFact = struct { predicate: Id, outcome: bool };

    /// The taken edge records the cursor before its branch. Only the
    /// fallthrough path is dominated by the edge step itself. A join
    /// with a single conditional predecessor proves the opposite case.
    /// A multi-way join retains only its common dominator's facts.
    fn branchFact(s: *const Step) ?BranchFact {
        const edge = switch (s.op) {
            .edge => |e| e,
            .join => |j| if (j.edges.next == null) j.edges else return null,
            else => return null,
        };
        if (edge.condition == .always) return null;
        const taken = s.op == .join;
        return .{ .predicate = edge.predicate, .outcome = if (taken) edge.condition == .yes else edge.condition == .no };
    }

    fn predicateValue(g: *const Graph, pred: Id) ?bool {
        const source = g.sources.items[pred];
        if (source == .literal and source.literal.isBool()) return source.literal.is(V.yes);
        var at = g.cursor;
        for (0..64) |_| {
            if (at == none) break;
            const s = &g.steps.items[at];
            if (s.op == .header) break;
            if (branchFact(s)) |fact| if (fact.predicate == pred) return fact.outcome;
            at = s.prev;
        }
        return null;
    }

    const Branch = enum { both, taken, fallthrough };

    fn nullTest(g: *Graph, id: Id, kind: Test, invert: bool) Error!Id {
        std.debug.assert(kind != .truthy);
        // Only the loose comparison can match an undetectable object.
        // Keep the normal check for unknown values and internal sentinels.
        const excluded = switch (g.known(id)) {
            .number, .boolean, .string => true,
            .object => kind != .loosely_null,
            .unknown, .empty => false,
        };
        if (excluded) {
            g.expressions_removed += 1;
            return g.literal(V.boolean(invert));
        }
        return g.define(.{ .op = .{ .test_value = kind }, .x = id, .invert = invert }, .boolean);
    }

    fn branch(g: *Graph, f: *Frame, ins: bc.Inst, list: *?*Edge) Error!Branch {
        const kind: Test = switch (ins.op) {
            .if_true, .if_false => .truthy,
            .if_defined => .undef,
            .if_nullish, .if_not_nullish => .nullish,
            else => unreachable,
        };
        const condition = f.slots[ins.a];
        const pred = if (kind == .truthy) try g.truth(condition, false) else try g.nullTest(condition, kind, false);
        if (kind == .truthy and ins.c == 1) {
            if (ins.d != 0 and ins.e <= f.code.regs) @memset(f.slots[ins.e..f.code.regs], undef) else f.slots[ins.a] = undef;
        }
        const positive = ins.op == .if_true or ins.op == .if_nullish;
        if (g.predicateValue(pred)) |outcome| {
            g.branches_threaded += 1;
            if (outcome != positive) return .fallthrough;
            const next = try g.addEdge(list, f.slots[0..f.code.regs]);
            try g.append(.{ .op = .{ .edge = next } });
            return .taken;
        }
        const e = try g.addEdge(list, f.slots[0..f.code.regs]);
        e.predicate = pred;
        e.condition = if (positive) .yes else .no;
        try g.append(.{ .op = .{ .edge = e }, .x = pred });
        return .both;
    }

    fn compare(g: *Graph, f: *Frame, ins: bc.Inst) Error!void {
        const x = f.slots[ins.b];
        const y = f.slots[ins.c];
        switch (ins.op) {
            .eq, .ne, .strict_eq, .strict_ne => {
                for ([_]Id{ x, y }, [_]Id{ y, x }) |id, other| {
                    const src = g.sources.items[id];
                    if (src != .literal or !src.literal.nullish()) continue;
                    const strict = ins.op == .strict_eq or ins.op == .strict_ne;
                    const kind: Test = if (!strict) .loosely_null else if (src.literal.is(V.nil)) .nil else .undef;
                    const invert = ins.op == .ne or ins.op == .strict_ne;
                    f.slots[ins.a] = try g.nullTest(other, kind, invert);
                    return;
                }
            },
            else => {},
        }
        if (ins.op == .eq or ins.op == .ne) {
            if (g.known(x) == .object and g.known(y) == .object) {
                f.slots[ins.a] = try g.define(.{ .op = .identity, .x = x, .y = y, .invert = ins.op == .ne }, .boolean);
                return;
            }
            if (@import("jit_equality.zig").checkedTarget(ins.feedback)) |address| {
                f.slots[ins.a] = try g.define(.{
                    .op = .{ .checked_eq = address },
                    .x = x,
                    .y = y,
                    .invert = ins.op == .ne,
                    .before = try f.save(g.a),
                }, .boolean);
                return;
            }
        }
        if ((ins.op == .eq or ins.op == .ne) and (ins.feedback == .strings or ins.feedback == .interned_strings)) {
            // Abstract equality is strict equality for two strings.
            // Resume *before* coercion if either side changes type.
            for ([_]Id{ x, y }) |id| if (g.known(id) != .string) {
                try g.append(.{ .op = .string, .x = id, .before = try f.save(g.a) });
            };
            f.slots[ins.a] = try g.define(.{ .op = .strict, .x = x, .y = y, .invert = ins.op == .ne }, .boolean);
            return;
        }
        if (@import("jit_equality.zig").strict(ins.op)) {
            const first = g.known(x);
            const second = g.known(y);
            // Strict equality never converts operands. Only numbers
            // (NaN) can compare unequal to themselves.
            if (first != .unknown and first != .empty and second != .unknown and second != .empty and
                (first != second or (x == y and first != .number)))
            {
                const equal = first == second;
                f.slots[ins.a] = try g.literal(V.boolean(if (ins.op == .strict_eq) equal else !equal));
                g.expressions_removed += 1;
                return;
            }
            if (first == .object or second == .object or first == .boolean or second == .boolean) {
                // An object or boolean can only be strictly equal to the
                // same tagged value, regardless of the other operand.
                f.slots[ins.a] = try g.define(.{ .op = .identity, .x = x, .y = y, .invert = ins.op == .strict_ne }, .boolean);
                return;
            }
            if (first == .number or second == .number) {
                // Every non-number is a quiet NaN to the FP comparator.
                // A known number rules out equal reference operands.
                f.slots[ins.a] = try g.define(.{ .op = .{ .compare = ins.op }, .x = x, .y = y }, .boolean);
                return;
            }
            switch (ins.feedback) {
                .word, .number, .wide_offset, .objects => {},
                else => {
                    f.slots[ins.a] = try g.define(.{ .op = .strict, .x = x, .y = y, .invert = ins.op == .strict_ne }, .boolean);
                    return;
                },
            }
        }
        if (ins.feedback == .objects and (ins.op == .eq or ins.op == .ne or ins.op == .strict_eq or ins.op == .strict_ne)) {
            for ([_]Id{ x, y }) |id| if (g.known(id) != .object) {
                try g.append(.{ .op = .reference, .x = id, .before = try f.save(g.a) });
            };
            f.slots[ins.a] = try g.define(.{ .op = .identity, .x = x, .y = y, .invert = ins.op == .ne or ins.op == .strict_ne }, .boolean);
            return;
        }
        switch (ins.feedback) {
            .word, .number, .cold, .wide_offset => {},
            else => return error.Unsupported,
        }
        try g.number(f, x);
        try g.number(f, y);
        f.slots[ins.a] = try g.define(.{ .op = .{ .compare = ins.op }, .x = x, .y = y }, .boolean);
    }

    /// An ordinary transition can only introduce a writable data
    /// property. It cannot install a setter, change [[Prototype]] or
    /// make initialization fail. Retain the receiver's prototype
    /// across such additions unless an alias could have replaced a
    /// live method, its apply function or the constructor prototype.
    fn priorInstance(g: *Graph, callee: Id, plan: *const construction.Program) Id {
        var writes = Effects{};
        var at = g.cursor;
        while (at != none) : (at = g.steps.items[at].prev) {
            const step = &g.steps.items[at];
            writes.include(step);
            if (writes.affects("prototype")) return undef;
            if (plan.forwarded) |*forwarded| {
                if (writes.affects("apply") or writes.affects(forwarded.key)) return undef;
            }
            if (step.op != .construct or step.x != callee) continue;
            const prior = step.op.construct;
            if (prior.parents.items.len != 0 or prior.program != .instance) continue;
            if (plan.sameChecks(&prior.program.instance)) {
                g.guards_removed += 1;
                return step.result;
            }
        }
        return undef;
    }

    /// Reuse the constructor verifier's private field calculations. These
    /// expressions have no JS effects. A guard, including the final live
    /// prototype and initializer checks, can always resume at 'new' with
    /// its original evaluated operands. After success the instance is a
    /// normal tagged value and later exits must preserve its identity.
    fn construct(g: *Graph, f: *Frame, ins: bc.Inst, depth: u8) Error!Id {
        if (ins.e > recovery.max_regs or ins.d == bc.none or ins.evalScope() != null) return error.Unsupported;
        if (arrays.matches(ins)) return g.newArray(f, ins, depth);
        const ctor = ins.callTarget() orelse return error.Unsupported;
        if (!ctor.activated or ctor.owner != g.owner or ctor.tiering.request != .normal or ctor.eval_mode) return error.Unsupported;
        const extra: []const *bc.Code = if (ins.extra_targets == 0) &.{} else g.owner.extra.items[ins.extra_targets - 1].items();
        const forwarded = extra.len != 0;
        const frames: u8 = if (forwarded) 3 else 1;
        if (depth + frames > max_logical_depth or extra.len > 1) return error.Unsupported;
        const method = if (forwarded) extra[0] else ctor;
        if (method.owner != g.owner or !method.activated or method.eval_mode or method.tiering.request != .normal)
            return error.Unsupported;
        const limit = g.workLimit();
        // A verified forwarding wrapper is one target guard. Its apply
        // sequence is never expanded into SSA. Charge the initializer
        // body in full and retain all three frames in the depth guard.
        const cost = method.insts.len + @as(usize, @intFromBool(forwarded));
        if (cost > limit - g.work) return error.Unsupported;
        g.work += cost;
        var child = numeric.ChildLiteral{};
        const plan = numeric.Plan.instance(ins, if (forwarded) method else null, &child) orelse {
            if (!forwarded and ctor.kind != .function) return error.Unsupported;
            return g.enclose(f, ins, method, depth + frames);
        };
        if (plan.num_calls != 0 or plan.num_regions != 0 or plan.num_distinct != 0) return error.Unsupported;
        for (plan.fields[0..plan.num_fields]) |field| {
            if (!field.write or field.reg != bc.none or field.binding) return error.Unsupported;
        }

        const alloc = try g.a.create(Allocation);
        const fields = try g.a.alloc(Id, plan.num_fields);
        alloc.* = .{ .program = .{ .instance = construction.Program.init(f.pc, &plan) }, .fields = fields };
        if (forwarded) alloc.program.instance.forwarded = .{
            .key = construction.member(ctor) orelse return error.Unsupported,
            .code = method,
        };
        const before = try f.checkpoint(g.a);
        const callee = f.slots[ins.b];
        try g.guardCallee(.{ .op = .{ .target = ctor }, .x = callee, .before = before });
        var ids: [numeric.max_nodes]Id = undefined;
        for (plan.nodes[0..plan.len], 0..) |node, i| {
            ids[i] = switch (node.op) {
                .move => undef, // A key or the fresh receiver is used only by the verifier.
                .array, .object => undef, // The child is created after the final prototype check.
                .argument => blk: {
                    if (node.reg < ins.d or node.reg >= ins.d + ins.e) return error.Unsupported;
                    break :blk f.slots[node.reg];
                },
                .constant => try g.literal(node.value),
                // The verifier uses this node for the predicate of a
                // default argument. Fold only known primitive inputs.
                .not => blk: {
                    const id = ids[node.left];
                    const src = g.sources.items[id];
                    if (src == .literal and (src.literal.isNumber() or src.literal.isBool()))
                        break :blk try g.literal(V.boolean(@import("operations.zig").truthy(src.literal)));
                    break :blk try g.truth(id, false);
                },
                .lt, .le, .gt, .ge, .eq, .ne, .strict_eq, .strict_ne => try g.define(.{ .op = .{ .compare = node.op }, .x = ids[node.left], .y = ids[node.right] }, .boolean),
                .if_true => try g.select(ids[node.reg], ids[node.left], ids[node.right]),
                .add, .sub, .mul, .div, .mod, .pow, .neg, .bnot, .band, .bor, .bxor, .shl, .shr, .ushr => try g.define(.{
                    .op = if (node.op == .mod or node.op == .pow)
                        .{ .numeric_call = @import("arithmetic.zig").numericTarget(node.op) }
                    else
                        .{ .arithmetic = if (node.op == .neg) .mul else node.op },
                    .x = ids[node.left],
                    .y = if (node.op == .neg) try g.literal(V.num(-1)) else ids[node.right],
                }, .number),
                else => return error.Unsupported,
            };
            if (node.must_be_number) try g.number(f, ids[i]);
        }
        for (fields, plan.fields[0..plan.num_fields], 0..) |*id, field, i| {
            id.* = ids[field.current];
            if (i < shapes.inline_count and g.known(id.*) == .number)
                alloc.program.instance.numbers |= @as(u8, 1) << @intCast(i);
        }
        if (child.pc != bc.none) {
            var slots: numeric.FieldMask = 0;
            for (plan.fields[0..plan.num_fields], 0..) |field, i| {
                if (field.current == child.result) slots |= @as(numeric.FieldMask, 1) << @intCast(i);
            }
            if (slots == 0) return error.Unsupported;
            const inputs = try g.a.alloc(Id, child.count);
            for (inputs, child.inputs[0..child.count]) |*out, input| out.* = ids[input];
            const lit = try g.a.create(Allocation.Literal);
            lit.* = .{ .code = method, .pc = child.pc, .inputs = inputs, .fields = slots };
            alloc.literal = lit;
        }
        g.depth = @max(g.depth, depth + frames);
        g.calls += frames;
        const prior = g.priorInstance(callee, &alloc.program.instance);
        return g.define(.{ .op = .{ .construct = alloc }, .x = callee, .y = prior, .before = before }, .object);
    }

    /// A private parent may initialize other fields around one child.
    /// Retain the child's evaluated inputs across any reused temporaries.
    /// All other reads must be pure and guarded at the outer new. No
    /// projected operation may inspect this or either unpublished object.
    fn enclose(g: *Graph, f: *Frame, ins: bc.Inst, method: *bc.Code, depth: u8) Error!Id {
        const pc = construction.nestedInitializer(method) orelse return error.Unsupported;
        const ctor = ins.callTarget().?;
        const before = try f.checkpoint(g.a);
        const callee = f.slots[ins.b];
        try g.guardCallee(.{ .op = .{ .target = ctor }, .x = callee, .before = before });
        var body = Frame{ .code = method, .parent = before, .callee = undef, .projection = true, .slots = @splat(none) };
        const child = method.insts[pc];
        var target: Id = none;
        var arguments: [recovery.max_regs]Id = undefined;
        var names: [numeric.max_fields][]const u8 = undefined;
        var fields: [numeric.max_fields]Id = undefined;
        var count: u8 = 0;
        var child_index: u8 = undefined;
        var index: usize = 0;
        while (index < method.insts.len - 2) : (index += 1) {
            const op = method.insts[index];
            body.pc = @intCast(index);
            switch (op.op) {
                .declare_local => body.slots[op.a] = if (op.b == 1) undef else none,
                .constant => body.slots[op.a] = try g.literal(method.constants[op.b]),
                .argument => body.slots[op.a] = if (op.b < ins.e) f.slots[ins.d + op.b] else undef,
                .read_local, .move, .init_local => {
                    if (op.a == op.b and op.a < 3) continue;
                    if (op.b < 3 or body.slots[op.b] == none) return error.Unsupported;
                    body.slots[op.a] = body.slots[op.b];
                },
                .read_global => body.slots[op.a] = try g.readGlobal(&body, op),
                .get => {
                    if (body.slots[op.b] == none or body.slots[op.c] == none) return error.Unsupported;
                    g.named(&body, op, depth) catch |err| switch (err) {
                        error.Disjoint => return error.Unsupported,
                        error.OutOfMemory => return error.OutOfMemory,
                        error.Unsupported => return error.Unsupported,
                    };
                },
                .if_true, .if_false => {
                    const input = body.slots[op.a];
                    if (input == none or g.known(input) == .empty) return error.Unsupported;
                    const rhs = method.insts[index + 1];
                    const selected = method.constants[rhs.b];
                    if (selected.is(V.empty)) return error.Unsupported;
                    const pred = try g.truth(input, op.op == .if_false);
                    body.slots[op.a] = try g.select(pred, input, try g.literal(selected));
                    // This temporary is written only on the fallback arm.
                    body.slots[rhs.a] = none;
                    index += 2;
                },
                .construct => {
                    target = body.slots[op.b];
                    if (target == none or op.e > arguments.len) return error.Unsupported;
                    for (body.slots[op.d..][0..op.e], 0..) |id, i| {
                        if (id == none) return error.Unsupported;
                        arguments[i] = id;
                    }
                    body.slots[op.a] = none;
                },
                .set => {
                    const key = method.constants[op.e - 1];
                    if (!key.isString() or body.slots[op.b] == none) return error.Unsupported;
                    const source = g.sources.items[body.slots[op.b]];
                    if (source != .literal or !source.literal.is(key)) return error.Unsupported;
                    for (names[0..count]) |prior| if (std.mem.eql(u8, prior, key.bytes())) return error.Unsupported;
                    names[count] = key.bytes();
                    if (index == pc + 1) {
                        child_index = count;
                        fields[count] = undef;
                    } else {
                        const selected = body.slots[op.c];
                        if (selected == none or g.known(selected) == .empty) return error.Unsupported;
                        fields[count] = selected;
                    }
                    count += 1;
                },
                else => unreachable,
            }
        }
        body.pc = pc;
        body.slots[child.b] = target;
        @memcpy(body.slots[child.d..][0..child.e], arguments[0..child.e]);
        const id = try g.construct(&body, child, depth);
        const step = &g.steps.items[g.cursor];
        if (step.op != .construct) return error.Unsupported;
        const parents = &step.op.construct.parents;
        if (parents.items.len == construction.Inline.max_parents) return error.Unsupported;
        const member = if (ins.extra_targets != 0) construction.member(ctor) orelse return error.Unsupported else null;
        try parents.append(g.a, .{
            .program = construction.Program.enclosing(f.pc, names[0..count], member, method),
            .callee = callee,
            .fields = if (count > 1) try g.a.dupe(Id, fields[0..count]) else &.{},
            .child_index = child_index,
        });
        g.calls += if (member != null) @as(u16, 3) else 1;
        return id;
    }

    /// Array and new Array share overload resolution and live realm
    /// validation with the standalone fast path, including holes.
    fn newArray(g: *Graph, f: *Frame, ins: bc.Inst, depth: u8) Error!Id {
        if (depth >= max_logical_depth or ins.e > arrays.capacity) return error.Unsupported;
        const alloc = try g.a.create(Allocation);
        alloc.* = .{
            .program = .{ .array = .{ .count = @intCast(ins.e), .small = ins.feedback == .short_array } },
            .fields = try g.a.dupe(Id, f.slots[ins.d..][0..ins.e]),
        };
        g.depth = @max(g.depth, depth + 1);
        g.calls += 1;
        return g.define(.{
            .op = .{ .construct = alloc },
            .x = f.slots[ins.b],
            .before = try f.checkpoint(g.a),
        }, .object);
    }

    // Only a fresh literal may change layout without invalidating
    // earlier proofs. Do not cross control flow, uses or effects. A
    // record copy additionally requires an initially empty destination.
    fn freshRecord(g: *const Graph, target: Id, empty: bool) bool {
        var at = g.cursor;
        while (at != none) : (at = g.steps.items[at].prev) {
            const s = &g.steps.items[at];
            if (s.x == target or s.y == target or s.z == target) return false;
            switch (s.op) {
                .new_literal => |inputs| return s.result == target and (!empty or inputs.len == 0) and s.z == undef,
                .global, .captured, .field, .property, .builtin, .verified_call => {},
                else => return false,
            }
        }
        return false;
    }

    fn arrayMethod(g: *Graph, f: *Frame, ins: bc.Inst, depth: u8) Error!Id {
        const info = ins.builtinCall();
        if (ins.c == bc.none or info.revision == 0 or depth + 3 > max_logical_depth or
            ins.feedback == .generic) return error.Unsupported;
        const before = try f.save(g.a);
        try g.guardCallee(.{ .op = .{ .builtin = info.revision }, .x = f.slots[ins.b], .before = before });
        const args = try g.a.dupe(Id, f.slots[ins.d..][0..ins.e]);
        g.depth = @max(g.depth, depth + 3);
        g.calls += 1;
        const method = ArrayMethod{ .kind = info.intrinsic, .arguments = args };
        if (method.mutates()) g.writes += 1;
        return g.define(.{
            .op = .{ .array_method = method },
            .x = f.slots[ins.c],
            .before = before,
        }, switch (info.intrinsic) {
            .array_shift => .unknown,
            .array_unshift => .number,
            else => .object,
        });
    }

    // The push and pop may belong to different JS frames. Require a
    // straight-line sequence of guarded reads and targets between them.
    // No branch, store through an alias, helper or backedge may intervene.
    fn pushed(g: *const Graph, array: Id) ?Id {
        var i = g.steps.items.len;
        var at = g.cursor;
        while (i != 0 and at != none) {
            i -= 1;
            if (i != at) return null;
            const s = g.steps.items[i];
            if (s.branch != null or s.alternate != null) return null;
            switch (s.op) {
                .property, .field, .target, .builtin, .verified_call, .elided => {},
                .resize => |kind| return if (kind == .push and s.x == array) s.y else null,
                else => return null,
            }
            at = s.prev;
        }
        return null;
    }

    fn resize(g: *Graph, f: *Frame, ins: bc.Inst, depth: u8) Error!Id {
        const info = ins.builtinCall();
        const push = info.intrinsic == .push;
        if (ins.c == bc.none or info.revision == 0 or depth >= max_logical_depth or
            ins.e != @intFromBool(push)) return error.Unsupported;
        const before = try f.save(g.a);
        try g.guardCallee(.{ .op = .{ .builtin = info.revision }, .x = f.slots[ins.b], .before = before });
        const receiver = f.slots[ins.c];
        const tail = if (push) null else g.pushed(receiver);
        const result = if (tail) |input_id| forwarded: {
            // The first call still commits at its original location. A
            // failed method check before this point must see the new tail.
            try g.append(.{ .op = .{ .resize = .pop_pushed }, .x = receiver, .before = before });
            g.guards_removed += 1;
            g.loads_removed += 1;
            break :forwarded input_id;
        } else try g.define(.{
            .op = .{ .resize = if (push) .push else .pop },
            .x = receiver,
            .y = if (push) f.slots[ins.d] else undef,
            .before = before,
        }, if (push) .number else .unknown);
        g.depth = @max(g.depth, depth + 1);
        g.writes += 1;
        g.calls += 1;
        return result;
    }

    // Reuse the own-slot check or the complete negative lookup of
    // a dominating read. The value can itself be undefined.
    // Stop at possible mutations. A join can include a write through an
    // alias and a fresh iteration must repeat its own lookup.
    fn priorOwn(g: *const Graph, receiver: Id, key: Id) ?bool {
        var at = g.cursor;
        while (at != none) : (at = g.steps.items[at].prev) {
            const step = g.steps.items[at];
            switch (step.op) {
                // The same proof that permits reading a slot by cursor
                // also proves ownership. builtinOperation still guards
                // the evaluated method and any Function.prototype.call.
                .enumeration => return if (g.enumerationCursor(receiver, key) != null) true else null,
                .keyed => |access| if (step.x == receiver and step.y == key) {
                    return access.absence == null;
                },
                .put_keyed => return if (step.x == receiver and step.y == key) true else null,
                .field, .store => |p| {
                    if (step.x == receiver and p.entry.shape > shapes.array and p.inherited == null) {
                        const source = g.sources.items[key];
                        if (source == .literal and source.literal.isString() and std.mem.eql(u8, source.literal.bytes(), p.key))
                            return true;
                    }
                    if (step.op == .store) return null;
                },
                .join => |j| if (j.effects.layout or j.effects.keys != 0 or j.effects.resize or j.effects.descriptors or j.effects.elements) return null,
                .elided, .object, .reference, .string, .number, .property, .primitive, .captured, .lexical, .global, .target, .builtin, .verified_call, .test_value, .compare, .identity, .edge, .type_is, .typeof => {},
                else => return null,
            }
        }
        return null;
    }

    // A call in tail position transfers only to a JS function. A
    // successful native guard keeps this activation, including its
    // original call instruction for a late proxy or conversion exit.
    fn builtinOperation(g: *Graph, f: *Frame, ins: bc.Inst, depth: u8) Error!Id {
        const info = ins.builtinCall();
        const kind = info.intrinsic;
        if (info.revision == 0 or info.via_call) return error.Unsupported;
        const frames: u8 = switch (kind) {
            .string_replace => 4,
            .sum_precise, .own_call, .regexp_test, .typed_slice => 2,
            else => 1,
        };
        if (depth + frames > max_logical_depth) return error.Unsupported;
        const before = try f.save(g.a);
        try g.guardCallee(.{ .op = .{ .builtin = info.revision }, .x = f.slots[ins.b], .before = before });
        g.depth = @max(g.depth, depth + frames);
        g.calls += frames;
        const recv = if (ins.c != bc.none) f.slots[ins.c] else undef;
        var first = if (ins.e >= 1) f.slots[ins.d] else undef;
        if ((kind == .number_call and g.known(first) == .number) or
            (kind == .boolean_call and g.known(first) == .boolean)) return first;
        if ((kind == .own_method and ins.e >= 1) or ((kind == .has_own or kind == .own_call) and ins.e >= 2)) {
            const method = kind == .own_method;
            const base = if (method) recv else first;
            const key = if (method) first else f.slots[ins.d + 1];
            if (g.priorOwn(base, key)) |present| known: {
                // The evaluated method and its .call function can
                // each be replaced independently. Bail at the call.
                if (kind == .own_call) {
                    if (ins.extra_targets == 0) break :known;
                    const partner = g.owner.extra.items[ins.extra_targets - 1].partner_revision;
                    if (partner == 0) break :known;
                    try g.guardCallee(.{ .op = .{ .builtin = partner }, .x = recv, .before = before });
                }
                g.guards_removed += 1;
                g.loads_removed += 1;
                return g.literal(V.boolean(present));
            }
        }
        if (kind.readsCharacter() or kind.stringSearch()) {
            try g.guardString(f, recv);
            // ToIntegerOrInfinity(undefined) is zero, including when
            // the index was omitted. Dynamic coercions exit at the call.
            if (kind.readsCharacter()) {
                if (first == undef) first = try g.literal(V.int(0));
                try g.number(f, first);
            }
        }
        return g.define(.{
            .op = .{ .builtin_op = kind },
            .x = recv,
            .y = first,
            // lastIndexOf distinguishes a missing offset from undefined.
            .z = if (ins.e >= 2) f.slots[ins.d + 1] else if (kind == .array_last_index_of) try g.literal(V.empty) else undef,
            .before = before,
        }, switch (kind) {
            .number_call, .sum_precise, .charCodeAt, .indexOf, .lastIndexOf, .array_index_of, .array_last_index_of => .number,
            .codePointAt, .map_get, .regexp_exec => .unknown,
            .object_keys, .typed_slice, .map_set, .set_add => .object,
            .string_call, .string_replace, .slice, .substring, .substr, .trim, .trimStart, .trimEnd => .string,
            else => .boolean,
        });
    }

    fn capture(g: *Graph, f: *Frame, index: Index) Error!Id {
        if (index >= f.code.captures.len or index >= 1 << 20) return error.Unsupported;
        if (g.priorCapture(f.callee, index)) |value_id| {
            g.guards_removed += 1;
            g.loads_removed += 1;
            return value_id;
        }
        return g.define(.{ .op = .{ .captured = index }, .x = f.callee, .before = try f.checkpoint(g.a) }, .unknown);
    }

    fn storeCapture(g: *Graph, f: *Frame, index: Index, input: Id) Error!void {
        if (f.projection or index >= f.code.captures.len or index >= 1 << 20 or g.known(input) == .empty) return error.Unsupported;
        const checked = g.priorCapture(f.callee, index) != null;
        if (checked) g.guards_removed += 1;
        // The store lists an old cell for the next minor collection inline,
        // just like the ordinary write_up instruction.
        try g.append(.{
            .op = .{ .store_capture = index },
            .x = f.callee,
            .y = input,
            .checked = checked,
            .before = if (checked) null else try f.save(g.a),
        });
        g.writes += 1;
    }

    fn forwardBinding(g: *Graph, f: *Frame, pc: u8) Error!Id {
        const ins = f.code.insts[pc];
        return switch (ins.op) {
            .constant => g.literal(f.code.constants[ins.b]),
            .read_global => g.readGlobal(f, ins),
            .read_up => g.capture(f, ins.b),
            else => error.Unsupported,
        };
    }

    fn guardProtocol(g: *Graph, protocol: @import("protectors.zig").Guard, parent: ?*const recovery.State) Error!void {
        var at = g.cursor;
        var writes = Effects{};
        while (at != none) : (at = g.steps.items[at].prev) {
            const s = &g.steps.items[at];
            if (s.op == .protector and s.op.protector == protocol) {
                g.guards_removed += 1;
                return;
            }
            writes.include(s);
            if (writes.layout or writes.affects(if (protocol == .function_apply) "apply" else "next")) break;
        }
        try g.append(.{ .op = .{ .protector = protocol }, .before = parent });
    }

    // A successful projected wrapper performs only immutable instruction
    // reads, guarded binding loads and primitive arithmetic. Its first
    // observable operation is the original call on a miss. Never expose a
    // synthetic arguments object or repeat the caller's argument effects.
    fn projectMath(g: *Graph, code: *bc.Code, plan: math_forward.Plan, callee: Id, args: []const Id, parent: ?*const recovery.State, depth: u8) Error!Id {
        const protocol = plan.protocol() orelse return error.Unsupported;
        if (!protocol.intact(g.protectors) or depth + 2 > max_logical_depth) return error.Unsupported;
        var f = Frame{ .code = code, .parent = parent, .callee = callee, .projection = true };
        const target = try g.forwardBinding(&f, plan.target);
        try g.guardCallee(.{ .op = .{ .builtin = plan.revision }, .x = target, .before = parent });
        try g.guardProtocol(protocol, parent);
        if (plan.receiver != 0) _ = try g.forwardBinding(&f, plan.receiver);
        g.calls += 1;
        g.depth = @max(g.depth, depth + 2);
        const result = try g.mathPrimitive(&f, plan.op, args);
        try g.append(.{ .op = .math_forward });
        return result;
    }

    fn intrinsic(g: *Graph, f: *Frame, ins: bc.Inst, depth: u8) Error!Id {
        const info = ins.builtinCall();
        if (info.revision == 0 or info.intrinsic != .math or ins.feedback != .number) return error.Unsupported;
        const op = info.math_op;
        if (ins.e != op.arity()) return error.Unsupported;
        const callee = f.slots[ins.b];
        try g.guardCallee(.{ .op = .{ .builtin = info.revision }, .x = callee, .before = try f.save(g.a) });
        g.depth = @max(g.depth, depth + 1);
        g.calls += 1;
        return g.mathPrimitive(f, op, f.slots[ins.d..][0..ins.e]);
    }

    // Both identities are observed on the same invocation. For .call
    // guard the evaluated call function and its receiver separately.
    // For .bind the exact wrapper fixes the native target and prefix
    // length. Read its actual arguments after that guard. No wrapper
    // or bound value is retained in feedback or machine code.
    fn mathInvocation(g: *Graph, f: *Frame, ins: bc.Inst, depth: u8) Error!Id {
        const info = ins.builtinCall();
        if (ins.extra_targets == 0 or info.revision == 0 or ins.feedback == .generic or depth + 2 > max_logical_depth)
            return error.Unsupported;
        const partner = g.owner.extra.items[ins.extra_targets - 1].partner_revision;
        if (partner == 0) return error.Unsupported;
        const arity = info.math_op.arity();
        const before = try f.save(g.a);
        const callee = f.slots[ins.b];
        var inputs: [2]Id = undefined;
        if (info.intrinsic == .math_bound) {
            if (ins.e > arity) return error.Unsupported;
            try g.guardCallee(.{ .op = .{ .builtin = partner }, .x = callee, .before = before });
            const count = arity - ins.e;
            for (inputs[0..count], 0..) |*input, i| {
                input.* = try g.define(.{ .op = .{ .bound_argument = @intCast(i) }, .x = callee }, .unknown);
            }
            @memcpy(inputs[count..arity], f.slots[ins.d..][0..ins.e]);
        } else {
            if (ins.c == bc.none or ins.e != arity + 1) return error.Unsupported;
            try g.guardCallee(.{ .op = .{ .builtin = info.revision }, .x = callee, .before = before });
            try g.guardCallee(.{ .op = .{ .builtin = partner }, .x = f.slots[ins.c], .before = before });
            @memcpy(inputs[0..arity], f.slots[ins.d..][1..ins.e]);
        }
        g.calls += 2;
        g.depth = @max(g.depth, depth + 2);
        const result = try g.mathPrimitive(f, info.math_op, inputs[0..arity]);
        try g.append(.{ .op = .math_invocation });
        return result;
    }

    // Shared by ordinary and projected calls. Guard both operands
    // before doing either conversion so a side exit can still run the
    // original ToPrimitive hooks in their original order.
    fn mathPrimitive(g: *Graph, f: *Frame, op: @import("math_ops.zig").Operation, args: []const Id) Error!Id {
        std.debug.assert(args.len == op.arity());
        const arg = args[0];
        try g.number(f, arg);
        if (args.len == 2) try g.number(f, args[1]);
        if (op.direct()) return g.define(.{ .op = .{ .math = op }, .x = arg, .y = if (args.len == 2) args[1] else undef }, .number);
        const other = if (args.len == 2) args[1] else try g.literal(V.int(0));
        return g.define(.{ .op = .{ .numeric_call = op.address() }, .x = arg, .y = other }, .number);
    }

    // Do not speculate past the first untrained operation on a branch.
    // Preserve its exact inputs and let baseline record any newly executed
    // behavior. A straight-line region with no normal return is rejected.
    pub fn untrained(code: *const bc.Code, pc: Index) bool {
        const ins = code.insts[pc];
        return switch (ins.op) {
            // The indexed feedback belongs to the consuming instruction.
            // Exit before index_key so ToPropertyKey runs exactly once.
            .index_key => blk: {
                if (pc + 1 >= code.insts.len) break :blk false;
                const use = code.insts[pc + 1];
                if ((use.op != .get and use.op != .set) or use.e != 0 or use.indexed != .dense) break :blk false;
                break :blk (use.cache() orelse break :blk false).array_access == .unseen;
            },
            .read_global => ins.c == bc.none and code.globals[ins.b].epoch == 0,
            .call, .construct => ins.slot == .empty,
            .get, .set => blk: {
                // A fixed site with no storage has not run yet. Treat
                // its first access like an empty feedback table.
                const site = ins.cache() orelse break :blk ins.slot == .pending_property;
                if (ins.op == .set and site.dictionary_hint != 0) break :blk false;
                break :blk ins.e != 0 and !ins.feedback.viewAccessor() and ins.feedback != .view_method and site.entries[0].shape == 0 and site.paths == null and site.readPrototype().revision == 0 and site.readPrimitive().kind == .unseen;
            },
            .add, .sub, .mul, .div, .mod, .pow, .band, .bor, .bxor, .shl, .shr, .ushr => ins.feedback == .cold,
            else => false,
        };
    }

    /// Shift only the analysis view. Recovery reads the original call
    /// from the parent frame, including when it was in tail position.
    fn forwardSite(ins: bc.Inst, target: *bc.Code) ?bc.Inst {
        const info = ins.builtinCall();
        if (ins.op != .call or info.intrinsic != .function_call or info.revision == 0 or
            ins.c == bc.none or ins.d == bc.none or ins.e == bc.none) return null;
        var site = ins;
        site.b = ins.c;
        site.c = if (ins.e == 0) bc.none else ins.d;
        if (ins.e != 0) {
            site.d += 1;
            site.e -= 1;
        }
        // The native builtin itself cannot be tail-transferred.
        site.tail = false;
        site.extra_targets = 0;
        site.record(.target, target);
        return site;
    }

    // A conditional own-property check can lead to a compact update
    // or to initialization of a missing property. Only retry the
    // untouched outer call when the entire prefix is replayable.
    fn creationBranch(g: *Graph) bool {
        var at = g.cursor;
        var split: Id = none;
        var predicate: Id = undef;
        while (at != none) : (at = g.steps.items[at].prev) {
            const step = &g.steps.items[at];
            if (step.alternate != null or step.insertion != null) return false;
            switch (step.op) {
                .join => |j| {
                    if (split != none or j.edges.next != null or j.edges.condition != .no) return false;
                    split = at;
                    predicate = j.edges.predicate;
                },
                .builtin_op => |kind| {
                    if (split == none or predicate != step.result) return false;
                    switch (kind) {
                        .own_method, .own_call, .has_own => {},
                        else => return false,
                    }
                    const base = if (kind == .own_method) step.x else step.y;
                    const key = if (kind == .own_method) step.y else step.z;
                    for (g.steps.items[at + 1 .. split]) |s| {
                        if (s.op == .keyed and s.x == base and s.y == key and !s.enumeratedRead()) {
                            predicate = none;
                            break;
                        }
                    } else return false;
                },
                .target, .builtin, .property, .field, .captured, .object, .reference, .lexical, .global => {},
                else => return false,
            }
        }
        return split != none and predicate == none;
    }

    /// A nested polymorphic site dispatches on the evaluated callee. Each
    /// arm starts with exactly the same dominating proofs and memory state.
    /// Only a miss of every trained target resumes the parent at the call.
    // Inline the base case of a branching recursion. An invocation on
    // the recursive path can use the ordinary call entry only if its
    // entire prefix is repeatable. A join with several predecessors
    // could hide an effect outside the immediate dominator chain.
    fn recursiveBranch(g: *Graph) bool {
        var split: Id = none;
        var at = g.cursor;
        while (at != none) : (at = g.steps.items[at].prev) {
            switch (g.steps.items[at].op) {
                .target, .number, .string, .reference, .object, .field, .property, .captured, .global, .lexical, .compare, .identity, .test_value, .number_truth, .arithmetic => {},
                .edge => if (split == none) {
                    split = at;
                },
                .join => |join| {
                    if (join.edges.next != null) return false;
                    if (split == none) split = at;
                },
                else => return false,
            }
        }
        if (split == none) return false;
        // The ordinary entry still holds the evaluated outer operands.
        // Drop the inner argument computation on this path only. Every
        // pending edge originates at or before the split.
        g.steps.shrinkRetainingCapacity(split + 1);
        g.cursor = split;
        return true;
    }

    fn dispatch(g: *Graph, f: *Frame, ins: bc.Inst, caller_depth: u8) Error!Id {
        const parent = try f.save(g.a);
        const info = ins.builtinCall();
        const via_call = info.intrinsic == .function_call;
        var extra: []const *bc.Code = if (ins.extra_targets == 0) &.{} else g.owner.extra.items[ins.extra_targets - 1].items();
        var site = ins;
        site.extra_targets = 0;
        var depth = caller_depth + 1;
        if (via_call) {
            if (extra.len == 0) return error.Unsupported;
            site = forwardSite(ins, extra[0]) orelse return error.Unsupported;
            try g.guardCallee(.{ .op = .{ .builtin = info.revision }, .x = f.slots[ins.b], .before = parent });
            extra = extra[1..];
            depth += 1;
            g.calls += 1;
        }
        const callee = f.slots[site.b];
        const self = if (site.c == bc.none) undef else f.slots[site.c];
        const args = f.slots[site.d..][0..site.e];
        if (extra.len != 0) if (g.callback) |callback| {
            const actual_source = g.sources.items[callee];
            if (actual_source == .input and actual_source.input == callback.reg and
                (site.callTarget() == callback.code or std.mem.findScalar(*bc.Code, extra, callback.code) != null))
            {
                site.record(.target, callback.code);
                extra = &.{};
            }
        };
        // A shared helper may have seen several codes, while the
        // caller has already selected one on this control-flow path.
        if (extra.len != 0) if (g.calleeProof(g.cursor, callee)) |prior| {
            if (prior.op != .target) return error.Unsupported;
            const target = prior.op.target;
            if (site.callTarget() != target and std.mem.findScalar(*bc.Code, extra, target) == null)
                return error.Unsupported;
            site.record(.target, target);
            extra = &.{};
        };
        if (extra.len == 0) return g.enter(site, callee, self, args, parent, depth, via_call);
        const arms: u8 = if (g.steps.capacity == loop_nodes) loop_alternates else max_alternates;
        if (g.deep_chain or extra.len > arms - g.alternates) return error.Unsupported;
        g.alternates += @intCast(extra.len);
        g.guards_removed += @intCast(2 * extra.len); // One tag and realm check for the set.
        const cursor = g.cursor;
        var returns: ?*Edge = null;
        for (0..extra.len + 1) |i| {
            var candidate = site;
            if (i != 0) candidate.record(.target, extra[i - 1]);
            const guard = g.steps.items.len;
            const value_id = try g.enter(candidate, callee, self, args, parent, depth, via_call);
            const e = try g.addEdge(&returns, &.{value_id});
            if (i == extra.len) break;
            const alternate = try g.a.create(Alternate);
            alternate.* = .{};
            std.debug.assert(g.steps.items[guard].op == .target);
            g.steps.items[guard].alternate = alternate;
            try g.append(.{ .op = .{ .edge = e } });
            g.cursor = cursor;
            try g.append(.{ .op = .{ .alternate = alternate } });
        }
        var result_id: [1]Id = undefined;
        try g.merge(returns.?, &result_id, 1);
        return result_id[0];
    }

    fn absentArgument(g: *Graph, f: *Frame) Error!void {
        if (!g.protectors.no_elements) return error.Unsupported;
        try g.append(.{ .op = .{ .protector = .no_elements }, .before = try f.checkpoint(g.a) });
    }

    // Successful reads leave the list virtual. A miss must resume before
    // the key conversion or inherited getter that could expose the object.
    fn argumentRead(g: *Graph, f: *Frame, ins: bc.Inst, args: []const Id) Error!Id {
        if (f.slots[ins.b] != undef) return error.Unsupported;
        if (ins.e != 0) {
            if (!ins.argumentsLength(f.code)) return error.Unsupported;
            return g.literal(V.int(args.len));
        }
        const id = f.slots[ins.c];
        if (id == none) return error.Unsupported;
        const key = g.sources.items[id];
        if (key == .literal) {
            if (key.literal.isString() and std.mem.eql(u8, key.literal.bytes(), "length"))
                return g.literal(V.int(args.len));
            const index = key.fixedIndex() orelse return error.Unsupported;
            if (index < args.len) return args[index];
            try g.absentArgument(f);
            return undef;
        }
        // Bound code growth for a data-dependent read. A proven index
        // range can save the index guard and discard impossible choices.
        if (args.len == 0 or args.len > 8) return error.Unsupported;
        const proof = g.indexProof(id);
        var first: usize = 0;
        var end = args.len;
        var selected: Id = undef;
        if (proof.limit != null and proof.limit.? < std.math.maxInt(u32)) {
            first = proof.offset;
            if (proof.limit.? >= args.len) {
                try g.absentArgument(f);
                if (first >= args.len) return undef;
            } else {
                end = proof.limit.? + 1;
                selected = args[first];
                first += 1;
            }
        } else {
            try g.append(.{ .op = .{ .argument_index = @intCast(args.len) }, .x = id, .before = try f.checkpoint(g.a) });
            selected = args[0];
            first = 1;
        }
        for (args[first..end], first..) |arg, i| {
            const test_key = try g.literal(V.int(i));
            const pred = try g.define(.{ .op = .{ .compare = .eq }, .x = id, .y = test_key }, .boolean);
            selected = try g.select(pred, arg, selected);
        }
        return selected;
    }

    // A bounded, pure arguments reduction has no array or object to
    // guard. Check every argument before its first use and preserve the
    // original addition order. Even a late miss can retry the whole call.
    fn argumentSum(g: *Graph, plan: @import("jit_dense_sum.zig"), args: []const Id, parent: ?*const recovery.State) Error!Id {
        if (plan.start != .literal or plan.factor != .literal) return error.Unsupported;
        var sum = try g.literal(plan.start.literal);
        const scale = if (plan.offset) |offset| V.num(plan.factor.literal.asNum() + offset.asNum()) else plan.factor.literal;
        for (args) |arg| {
            if (g.known(arg) != .number) {
                if (g.sources.items[arg] == .literal or g.known(arg) != .unknown) return error.Unsupported;
                try g.append(.{ .op = .number, .x = arg, .before = parent });
            }
            const item = if (!plan.square and scale.is(V.int(1))) arg else try g.define(.{
                .op = .{ .arithmetic = .mul },
                .x = arg,
                .y = if (plan.square) arg else try g.literal(scale),
            }, .number);
            sum = try g.define(.{ .op = .{ .arithmetic = .add }, .x = sum, .y = item }, .number);
        }
        g.loads_removed += @intCast(args.len);
        return sum;
    }

    fn enter(g: *Graph, site: bc.Inst, callee: Id, self: Id, args: []const Id, parent: ?*const recovery.State, depth: u8, via_call: bool) Error!Id {
        const code = site.callTarget() orelse return error.Unsupported;
        if (site.extra_targets != 0 or depth > max_logical_depth) return error.Unsupported;
        if (g.construction_receiver != undef) {
            // Constructor chains often go through Function.prototype.call.
            // The stack guard charges each native forwarding frame, but
            // only JavaScript frames consume recovery recipes.
            if (depth > recovery.max_depth) {
                var count: u8 = 1;
                var ancestor = parent;
                while (ancestor) |p| : (ancestor = p.parent) count += 1;
                if (count > recovery.max_depth) return error.Unsupported;
            }
        } else {
            if (depth > recovery.max_depth) return error.Unsupported;
            const extra_frame = g.alternates != 0 and g.root.heat >= 16;
            if (depth > max_depth + @as(u8, @intFromBool(extra_frame))) {
                if (!g.trainedChain()) return error.Unsupported;
                g.deep_chain = true;
            }
        }
        if (depth > 1 and !g.eligible(code)) return error.Unsupported;
        if (parent) |p| {
            if (recovery.Retry.blocksNested(p.code, p.pc, code)) return error.Unsupported;
        }
        std.debug.assert(g.eligible(code));
        const limit = g.workLimit();
        if (code.insts.len > limit - g.work) return error.Unsupported;
        g.work += code.insts.len;
        g.depth = @max(g.depth, depth);
        g.calls += 1;
        try g.guardCallee(.{ .op = .{ .target = code }, .x = callee, .before = parent });
        // Verify a short pure reduction before building per-instruction
        // recovery states. A miss can resume before entering the callee.
        const small_sum = args.len <= 3 or (args.len <= 12 and code.length == 0);
        if (site.op == .call and !via_call and !g.tier_controls and small_sum and code.length <= args.len and code.peak_backedges != 0) {
            const ArraySum = @import("jit_dense_sum.zig");
            if (ArraySum.analyze(code, depth)) |info| {
                if (info.array == null) {
                    const sum = try g.argumentSum(info, args, parent);
                    if (site.tail) try g.append(.{ .op = .tail_transfer });
                    return sum;
                }
                if (args.len > 3) return error.Unsupported;
                const plan = try g.a.create(ArraySum);
                plan.* = info;
                const result = try g.define(.{
                    .op = .{ .dense_sum = plan },
                    .x = if (args.len > 0) args[0] else undef,
                    .y = if (args.len > 1) args[1] else undef,
                    .z = if (args.len > 2) args[2] else undef,
                    .before = parent,
                }, .number);
                if (site.tail) try g.append(.{ .op = .tail_transfer });
                return result;
            }
        }
        // The target guard above and the original call state remain
        // live until the integer proof succeeds. A tail transfer counts
        // only on success. A miss still has the complete wrapper.
        if (parent != null and site.op == .call and !via_call and args.len <= 3 and
            code.optimized != null and code.optimized.?.series.len != 0)
        {
            if (try @import("jit_series.zig").Reduction.analyze(g.a, site)) |plan| {
                const result = try g.define(.{
                    .op = .{ .reduction = plan },
                    .x = if (args.len > 0) args[0] else undef,
                    .y = if (args.len > 1) args[1] else undef,
                    .z = if (args.len > 2) args[2] else undef,
                    .before = parent,
                }, .number);
                if (site.tail) try g.append(.{ .op = .tail_transfer });
                return result;
            }
        }
        // A successful probe of a closed recursion is a numeric leaf.
        // A miss precedes the call, including inside an outer loop with
        // visible stores. Reconstruct only the frames above it.
        if (site.op == .call and !site.tail and !via_call and site.c == bc.none and args.len > 0 and code.kind == .function and
            code.optimized != null and code.optimized.?.memo != null and code.tiering.stable())
        {
            return g.define(.{
                .op = .{ .memo = .{ .code = code, .depth = depth } },
                .x = callee,
                .y = args[0],
                .before = parent,
            }, .number);
        }
        if (site.op == .call and !via_call and !site.tail and code.length == 0) {
            if (math_forward.candidate(site)) |plan| return g.projectMath(code, plan, callee, args, parent, depth);
        }
        // A recent oversized standalone expansion can cost more
        // than the remaining graph. Cheap projections above and
        // a site under retraining still get a fresh attempt.
        if (g.reuse_budget and depth >= 3 and g.partial_site == null and
            g.work - code.insts.len <= 128 and code.inline_budget != 0 and
            code.inline_budget == @as(u8, 32) - @clz(code.heat | 15) and
            parent != null and !recovery.Retry.recorded(parent.?.code, parent.?.pc, code))
        {
            return error.Unsupported;
        }
        const facts = try live.analyze(g.a, code, g.reflect_arguments);
        var f = Frame{ .code = code, .parent = parent, .callee = callee, .via_call = via_call, .needed = facts.slots };
        if (site.op == .construct) {
            std.debug.assert(parent == null and depth == 1 and !via_call);
            const alloc = try g.a.create(Allocation);
            alloc.* = .{ .program = .{ .instance = .{ .pc = g.pc } }, .fields = &.{} };
            g.construction_receiver = try g.define(.{ .op = .{ .construct = alloc }, .x = callee }, .object);
            f.slots[1] = g.construction_receiver;
            f.slots[2] = callee;
        } else if (code.kind == .arrow) {
            // The code identity is shared across closures. Follow the
            // actual closure for both implicit registers. Derived-this
            // cells must use the ordinary call path, including the TDZ.
            f.slots[1] = try g.define(.{ .op = .{ .lexical = .receiver }, .x = callee, .before = parent }, .unknown);
            f.slots[2] = try g.define(.{ .op = .{ .lexical = .target }, .x = callee }, .unknown);
        } else if (site.c == bc.none) {
            f.slots[1] = if (code.strict) undef else try g.value(.global, .object);
        } else if (via_call and code.strict) {
            f.slots[1] = self;
        } else {
            // The ordinary call path handles primitive boxing and special
            // eval environments. A property check already proves objectness.
            if (g.known(self) != .object) try g.append(.{ .op = .object, .x = self, .before = parent });
            f.slots[1] = self;
        }
        if (via_call) try g.append(.{ .op = .forwarded_call });
        if (site.tail) {
            // Target and receiver failures above still resume the caller
            // at the .call. From here on it has been replaced. Keep the
            // evaluated arguments alive even if the caller's locals die.
            // The outermost operands remain in physical caller slots.
            if (parent) |caller| {
                const operands = try g.a.alloc(Id, args.len + 1);
                operands[0] = callee;
                @memcpy(operands[1..], args);
                f.invocation = operands;
                f.first_tail = if (caller.first_tail != bc.none) caller.first_tail else caller.pc;
                f.via_call = caller.via_call;
                f.parent = caller.parent;
            }
            try g.append(.{ .op = .tail_transfer });
        }
        // A function with two nested loops can have an acyclic hot
        // path. Omit both headers only in this case. Any reachable
        // .loop below still rejects the graph without a matching loop.
        const nested = facts.nested(code);
        if (nested and code.peak_backedges != 0) return error.Unsupported;
        var natural = try Loop.find(g.a, &f, if (nested) bc.none else facts.tail);
        var second = try Loop.find(g.a, &f, if (nested) bc.none else facts.second_tail);
        const incoming = try g.a.alloc(?*Edge, code.insts.len);
        @memset(incoming, null);
        var ret: ?*Edge = null;
        var active = true;
        var pending: usize = 0;
        while (f.pc < code.insts.len) : (f.pc += 1) {
            f.saved = null;
            // Finish even an unreachable latch before entering the
            // next preheader. The latter captures the merged locals
            // after all effects on whichever exit reached this block.
            if (second) |next| if (f.pc > facts.tail) {
                try g.finishAcyclic(natural.?);
                natural = next;
                second = null;
            };
            if (incoming[f.pc] != null) {
                const slots = f.slots[0..code.regs];
                if (active) _ = try g.addEdge(&incoming[f.pc], slots);
                try g.merge(incoming[f.pc].?, slots, f.needed.get(f.pc));
                pending -= 1;
                active = true;
            }
            if (!active) continue;
            if (natural) |loop| if (loop.head == f.pc) try g.startLoop(&f, loop);
            const ins = code.insts[f.pc];
            const a = ins.a;
            const b = ins.b;
            const optional = (pending != 0 or ret != null) and code.hasFeedback();
            const instruction = &code.insts[f.pc];
            if (optional and depth == 1 and parent == null and g.loops == 0 and natural == null and !g.tier_controls and
                site.op == .call and !site.tail and site.handler == bc.none and ins.op == .array and g.creationBranch())
            {
                try g.append(.{ .op = .exit });
                active = false;
                continue;
            }
            // Prefer complete coverage. Only consider an exit if the
            // original build really failed at this call. A caller with
            // backedges has no comparable activation count.
            errdefer {
                if (g.partial_site == null and optional and !g.widen_numbers and
                    (ins.op == .call or ins.op == .construct) and site.handler == bc.none and ins.handler == bc.none and
                    code.peak_backedges == 0 and code.heat >= 24 and ins.flags.samples != 0 and ins.flags.samples <= 2)
                    g.partial_site = instruction;
            }
            // Only a single virtual wrapper can finish directly into the
            // physical caller. For a native target keep that wrapper's
            // recipe. Require a trained prefix and another return path.
            const native_return = ins.op == .call and ins.tail and optional and g.calls > 1 and
                ins.builtinCall().intrinsic == .unsupported;
            const transfer = depth == 1 and parent == null and !site.tail and !via_call and site.op == .call and
                ins.op == .call and ins.tail and ins.handler == bc.none and !g.tier_controls and
                (native_return or ins.callTarget() != null) and
                natural == null and code.heat >= 16 and code.hasFeedback() and
                ins.e <= recovery.max_regs and ins.d != bc.none and ins.evalScope() == null;
            errdefer if (transfer and g.partial_site == null) {
                g.partial_site = instruction;
            };
            if (transfer and (native_return or g.transfer_pc == f.pc or g.partial_site == instruction or ins.callTarget().?.regs > recovery.max_regs)) {
                // A JavaScript target can replace the wrapper. A native
                // target runs with the wrapper visible on the stack.
                try g.append(.{ .op = .tail_invoke, .before = try f.save(g.a) });
                if (pending == 0 and ret == null) return undef;
                active = false;
                continue;
            }
            if (optional and ((g.partial_site == instruction and site.handler == bc.none) or untrained(code, f.pc))) {
                // A character wrapper already fuses a range test and
                // retries the original call for its unobserved suffix.
                // Keep it when the alternative is a partial inline.
                if (ins.op == .read_global) {
                    // A cold binding read may be the beginning of a
                    // throw path. A protected call must still reach the
                    // caller's compiled catch entry to train its handler.
                    if (site.handler != bc.none) return error.Unsupported;
                    if (@import("jit_character.zig").Wrapper.analyze(site)) |p| {
                        if (p.prefix != null) return error.Unsupported;
                    }
                }
                try g.append(.{ .op = .exit, .before = try f.save(g.a) });
                active = false;
                continue;
            }
            switch (ins.op) {
                .regexp => {
                    // Only the result survives the immediate return. Replay
                    // the literal and both arguments together on a miss.
                    if (g.tier_controls or depth + 4 > max_logical_depth) return error.Unsupported;
                    const spec = @import("regexp.zig").LiteralReplace.at(code, f.pc) orelse return error.Unsupported;
                    if (incoming[f.pc + 1] != null or incoming[f.pc + 2] != null) return error.Unsupported;
                    const op = code.insts[f.pc + 2];
                    if (spec.capture != bc.none and code.children[code.insts[f.pc + 1].b].captures[spec.capture].local) return error.Unsupported;
                    const before = try f.save(g.a);
                    try g.guardCallee(.{ .op = .{ .builtin = op.builtinCall().revision }, .x = f.slots[op.b], .before = before });
                    g.depth = @max(g.depth, depth + 4);
                    g.calls += 4;
                    f.slots[op.a] = try g.define(.{
                        .op = .{ .replace_literal = spec },
                        .x = f.slots[op.c],
                        .y = if (spec.capture == bc.none) undef else f.callee,
                        .before = before,
                    }, .string);
                    f.pc += 2;
                },
                .constant => f.slots[a] = try g.literal(code.constants[b]),
                .iterator => {
                    if (ins.c != 1 or ins.feedback != .record_keys) return error.Unsupported;
                    f.slots[a] = try g.define(.{ .op = .{ .enumeration = .start }, .x = f.slots[b], .before = try f.save(g.a) }, .object);
                },
                .next => {
                    if (ins.d != 0 or ins.feedback != .record_keys) return error.Unsupported;
                    // A for-in key is always a string. Undefined is the
                    // unique completion result, distinct from a guard miss.
                    const key = try g.define(.{ .op = .{ .enumeration = .next }, .x = f.slots[b], .y = g.enumHolder(f.slots[b]), .before = try f.save(g.a) }, .unknown);
                    f.slots[a] = key;
                    f.slots[ins.c] = try g.nullTest(key, .undef, false);
                },
                .array, .object => {
                    // Match the same terminal projection as the callee's
                    // own JIT. All initializers have already run. With no
                    // backedge, every incoming edge to this suffix is known.
                    if (natural == null) if (@import("jit_projection.zig").Plan.match(code, f.pc)) |plan| {
                        for (incoming[f.pc + 1 .. plan.end]) |destination| {
                            if (destination != null) break;
                        } else {
                            const result_id = switch (plan.result) {
                                .constant => |v| try g.literal(v),
                                .slot => |slot| f.slots[slot],
                            };
                            try g.append(.{ .op = .projected_return });
                            f.slots[code.insts[plan.end - 1].a] = result_id;
                            // Process the real return with the usual joins.
                            f.pc = plan.end - 2;
                            continue;
                        }
                    };
                    // Copy every evaluated operand before overwriting the
                    // destination, which can alias the first input.
                    const count = @import("jit_literal.zig").inputCount(ins);
                    const inputs: []const Id = if (count == 0) &.{} else try g.a.dupe(Id, f.slots[b..][0..count]);
                    // z is the initial length fact for arrays. A resize
                    // through any possible alias kills it.
                    const length = if (ins.op == .array) try g.literal(V.int(ins.c)) else undef;
                    f.slots[a] = try g.define(.{ .op = .{ .new_literal = inputs }, .z = length, .before = try f.save(g.a) }, .object);
                },
                .copy_props => {
                    if (ins.feedback != .record_copy or !g.freshRecord(f.slots[a], true)) return error.Unsupported;
                    try g.append(.{ .op = .{ .copy_record = .spread }, .x = f.slots[a], .y = f.slots[b], .before = try f.save(g.a) });
                    g.writes += 1;
                },
                // No binding in this frame is captured. A per-iteration
                // clone has no cell to duplicate and retains its value.
                .clone_local => {},
                .require_object => {
                    // A typed input is already coercible. For unknown
                    // inputs specialize on an object and let baseline
                    // perform primitive coercion or throw before any key.
                    const id = f.slots[a];
                    switch (g.known(id)) {
                        .empty => return error.Unsupported,
                        .unknown => try g.append(.{ .op = .reference, .x = id, .before = try f.save(g.a) }),
                        else => g.guards_removed += 1,
                    }
                },
                .declare_local => f.slots[a] = if (b == 1) undef else try g.literal(V.empty),
                .argument => f.slots[a] = if (b < args.len) args[b] else undef,
                .argument_get => f.slots[a] = try g.argumentRead(&f, ins, args),
                .callee => f.slots[a] = callee,
                .move, .init_local => f.slots[a] = f.slots[b],
                .read_local, .write_local => {
                    const slot = if (ins.op == .read_local) b else a;
                    if (g.known(f.slots[slot]) == .empty) return error.Unsupported;
                    f.slots[a] = f.slots[b];
                },
                .read_up => f.slots[a] = try g.capture(&f, b),
                .write_up => try g.storeCapture(&f, a, f.slots[b]),
                .read_global => f.slots[a] = try g.readGlobal(&f, ins),
                .write_global => try g.storeGlobal(&f, ins),
                .get, .set => {
                    if (ins.op == .set and ins.e == 0 and ins.d == bc.none and ins.indexed != .dense) {
                        // The second half of a read/modify/write uses the
                        // already evaluated key, not a second conversion.
                        _ = try g.view(&f, ins, f.slots[a], f.slots[b], f.slots[ins.c]);
                    } else g.named(&f, ins, depth) catch |err| switch (err) {
                        error.Disjoint => {
                            if (depth == 1) return error.Unsupported;
                            try g.append(.{ .op = .exit, .before = try f.save(g.a) });
                            active = false;
                            if (pending == 0 and ret == null) {
                                if (natural) |loop| try g.finishAcyclic(loop);
                                // No successful edge reaches this value.
                                return undef;
                            }
                        },
                        error.OutOfMemory => return error.OutOfMemory,
                        error.Unsupported => return error.Unsupported,
                    };
                },
                .index_key => {
                    if (f.pc + 1 >= incoming.len or incoming[f.pc + 1] != null) return error.Unsupported;
                    try g.element(&f, ins);
                },
                .pos, .to_numeric => {
                    if (g.known(f.slots[b]) == .boolean) {
                        f.slots[a] = try g.select(f.slots[b], try g.literal(V.int(1)), try g.literal(V.int(0)));
                        continue;
                    }
                    try g.number(&f, f.slots[b]);
                    f.slots[a] = f.slots[b];
                },
                .has => {
                    // A proven own data slot implies presence. A negative
                    // keyed lookup already checked the full prototype
                    // chain. Inherited reads alone prove neither here.
                    const receiver = f.slots[ins.c];
                    const key = f.slots[b];
                    if (g.priorOwn(receiver, key)) |present| {
                        g.loads_removed += 1;
                        g.guards_removed += 1;
                        f.slots[a] = try g.literal(V.boolean(present));
                    } else {
                        if (ins.feedback != .named_membership) return error.Unsupported;
                        f.slots[a] = try g.define(.{ .op = .membership, .x = receiver, .y = key, .before = try f.save(g.a) }, .boolean);
                    }
                },
                .typeof => f.slots[a] = try g.define(.{ .op = .typeof, .x = f.slots[b] }, .string),
                .type_is => {
                    const x = f.slots[b];
                    const expected: bc.RuntimeType = @fromBackingInt(@intCast(ins.c));
                    const invert = ins.d != 0;
                    f.slots[a] = switch (g.known(x)) {
                        .number => try g.literal(V.boolean((expected == .number) != invert)),
                        .boolean => try g.literal(V.boolean((expected == .boolean) != invert)),
                        .string => try g.literal(V.boolean((expected == .string) != invert)),
                        else => try g.define(.{ .op = .{ .type_is = expected }, .x = x, .invert = invert }, .boolean),
                    };
                },
                .to_string => {
                    // A primitive string already is its own conversion.
                    // The exit must precede this instruction, even when
                    // the next operation also guards a string operand.
                    const x = f.slots[b];
                    if (ins.feedback != .generic and g.known(x) != .string) return error.Unsupported;
                    try g.guardString(&f, x);
                    f.slots[a] = x;
                },
                .not => f.slots[a] = try g.truth(f.slots[b], true),
                .eq, .ne, .strict_eq, .strict_ne, .lt, .le, .gt, .ge => try g.compare(&f, ins),
                .if_true, .if_false, .if_nullish, .if_not_nullish, .if_defined, .jump => {
                    const dest = if (ins.op == .jump) a else b;
                    if (dest <= f.pc or dest >= code.insts.len) return error.Unsupported;
                    const first_edge = incoming[dest] == null;
                    if (ins.op == .jump) {
                        const next = try g.addEdge(&incoming[dest], f.slots[0..code.regs]);
                        try g.append(.{ .op = .{ .edge = next } });
                        active = false;
                    } else switch (try g.branch(&f, ins, &incoming[dest])) {
                        .fallthrough => continue,
                        .taken => active = false,
                        .both => {},
                    }
                    if (first_edge) pending += 1;
                },
                .add, .sub, .mul, .div, .mod, .pow, .inc, .dec, .neg, .band, .bor, .bxor, .shr, .ushr, .shl, .bnot => {
                    if (ins.op == .add and (ins.feedback == .string_add or ins.feedback == .integer_join)) {
                        if (ins.feedback == .integer_join and try g.projectJoin(&f, depth, incoming, natural)) continue;
                        const x = f.slots[b];
                        const y = f.slots[ins.c];
                        const strings = ins.feedback == .string_add;
                        if (strings) {
                            try g.guardString(&f, x);
                            try g.guardString(&f, y);
                        }
                        f.slots[a] = try g.define(.{
                            .op = .{ .concat = if (strings) .strings else .integer },
                            .x = x,
                            .y = y,
                            .before = try f.save(g.a),
                        }, .string);
                        continue;
                    }
                    switch (ins.feedback) {
                        .number, .word, .wide_offset, .cold => {},
                        // A single conversion hook can mark a previously
                        // numeric mask generic. On the bounded retry use
                        // the ordinary number guards on both inputs. Any
                        // non-number still exits before either conversion.
                        .generic => switch (ins.op) {
                            .band, .bor, .bxor, .shl, .shr, .ushr => if (!g.widen_numbers) return error.Unsupported,
                            else => return error.Unsupported,
                        },
                        else => return error.Unsupported,
                    }
                    const x = f.slots[b];
                    if (ins.op == .neg) {
                        const src = g.sources.items[x];
                        if (src == .literal and src.literal.isNumber()) {
                            // Preserve the sign of zero. A negative seed
                            // stays available for a preincrement proof.
                            f.slots[a] = try g.literal(V.num(-src.literal.asNum()));
                            continue;
                        }
                    }
                    const y = switch (ins.op) {
                        .inc, .dec => try g.literal(V.int(1)),
                        .neg => try g.literal(V.num(-1)),
                        .bnot => try g.literal(V.int(0)),
                        else => f.slots[ins.c],
                    };
                    try g.number(&f, x);
                    try g.number(&f, y);
                    const op: bc.Op = switch (ins.op) {
                        .inc => .add,
                        .dec => .sub,
                        .neg => .mul,
                        else => ins.op,
                    };
                    f.slots[a] = try g.define(.{
                        .op = if (op == .mod or op == .pow) .{ .numeric_call = @import("arithmetic.zig").numericTarget(op) } else .{ .arithmetic = op },
                        .x = x,
                        .y = y,
                    }, .number);
                },
                .construct => f.slots[a] = try g.construct(&f, ins, depth),
                .call => {
                    if (ins.e > recovery.max_regs or ins.d == bc.none or ins.evalScope() != null) return error.Unsupported;
                    if (optional and depth == 1 and !site.tail and !ins.tail and ins.callTarget() == code and
                        ins.extra_targets == 0 and natural == null and
                        (code.optimized == null or code.optimized.?.memo == null) and g.recursiveBranch())
                    {
                        try g.append(.{ .op = .exit });
                        g.recursive_exit = true;
                        active = false;
                        continue;
                    }
                    if (arrays.matches(ins)) {
                        f.slots[a] = try g.newArray(&f, ins, depth);
                        continue;
                    }
                    switch (ins.builtinCall().intrinsic) {
                        .array_index_of, .array_last_index_of, .array_includes, .sum_precise, .is_array, .object_keys, .own_method, .has_own, .own_call, .map_get, .map_has, .set_has, .map_delete, .map_set, .set_delete, .set_add, .number_call, .boolean_call, .string_call, .string_replace, .regexp_exec, .regexp_test, .typed_slice, .slice, .substring, .substr, .trim, .trimStart, .trimEnd, .charCodeAt, .codePointAt, .indexOf, .lastIndexOf, .includes, .startsWith, .endsWith => {
                            f.slots[a] = try g.builtinOperation(&f, ins, depth);
                            continue;
                        },
                        .object_assign, .object_freeze, .object_seal => |kind| {
                            const copying = kind == .object_assign;
                            if (ins.e != (if (copying) @as(u32, 2) else 1) or depth >= max_logical_depth) return error.Unsupported;
                            const target = f.slots[ins.d];
                            const revision = ins.builtinCall().revision;
                            if (revision == 0 or !g.freshRecord(target, copying)) return error.Unsupported;
                            const before = try f.save(g.a);
                            try g.guardCallee(.{ .op = .{ .builtin = revision }, .x = f.slots[ins.b], .before = before });
                            if (copying) {
                                try g.append(.{ .op = .{ .copy_record = .assign }, .x = target, .y = f.slots[ins.d + 1], .before = before });
                            } else {
                                // Integrity changes descriptors but preserves every
                                // field value and returns the original object.
                                try g.append(.{ .op = .{ .builtin_op = kind }, .y = target, .before = before });
                            }
                            g.depth = @max(g.depth, depth + 1);
                            g.writes += 1;
                            g.calls += 1;
                            f.slots[a] = target;
                            continue;
                        },
                        .math_call, .math_bound => {
                            f.slots[a] = try g.mathInvocation(&f, ins, depth);
                            continue;
                        },
                        .math => {
                            f.slots[a] = try g.intrinsic(&f, ins, depth);
                            continue;
                        },
                        .array_slice, .array_concat, .array_from, .array_with, .array_toReversed, .array_toSpliced, .array_shift, .array_unshift, .array_splice, .array_reverse, .array_fill, .array_copyWithin => {
                            f.slots[a] = try g.arrayMethod(&f, ins, depth);
                            continue;
                        },
                        .push, .pop => {
                            f.slots[a] = try g.resize(&f, ins, depth);
                            continue;
                        },
                        else => {},
                    }
                    f.slots[a] = try g.dispatch(&f, ins, depth);
                },
                .loop => {
                    try g.closeLoop(&f, natural orelse return error.Unsupported);
                    active = false;
                },
                .ret => {
                    const id = f.slots[a];
                    if (pending == 0 and ret == null) {
                        if (natural) |loop| try g.finishAcyclic(loop);
                        try g.finishResult(id);
                        return id;
                    }
                    const next = try g.addEdge(&ret, &.{id});
                    if (pending == 0) break;
                    try g.append(.{ .op = .{ .edge = next } });
                    active = false;
                },
                .throw => {
                    try g.append(.{ .op = .exit, .before = try f.save(g.a) });
                    active = false;
                },
                else => return error.Unsupported,
            }
        }
        if (natural) |loop| try g.finishAcyclic(loop);
        var out: [1]Id = undefined;
        try g.merge(ret orelse return error.Unsupported, &out, 1);
        return out[0];
    }
};

fn trained(a: Allocator, vm: *@import("vm.zig").Engine, src: []const u8) !?Graph {
    const caller = try vm.eval(src, "feedback.js");
    const code = @import("heap.zig").Object.from(caller).functionCode().?;
    for (code.insts, 0..) |ins, i| {
        if (ins.op == .call) return Graph.analyze(a, code, @intCast(i), ins, vm);
    }
    return error.MissingCall;
}

test "SSA keeps nested feedback and forwards dominating field and element loads" {
    if (!bc.supported) return error.SkipZigTest;
    const rt = @import("vm.zig");
    var vm = try rt.Engine.init(std.testing.allocator, .{ .jit = .baseline });
    defer vm.deinit();
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const graph = try trained(arena.allocator(), &vm,
        \\function leaf(o,i){return o.a[i]+o.x}
        \\function middle(o,i){let x=o.x;return leaf(o,i)+o.a[i]+x+o.y}
        \\function top(o,i){return middle(o,i)}
        \\top({x:3,y:1,a:[7,8]},1);top
    ) orelse return error.NoGraph;
    try std.testing.expectEqual(2, graph.depth);
    try std.testing.expectEqual(2, graph.calls);
    try std.testing.expectEqual(3, graph.fields);
    try std.testing.expectEqual(1, graph.elements);
    try std.testing.expectEqual(1, graph.bounds_removed);
    try std.testing.expectEqual(3, graph.loads_removed);
    try std.testing.expect(graph.guards_removed >= 3);
    for (graph.steps.items) |step| if (step.op == .element) {
        const inner = step.before.?;
        try std.testing.expectEqual(bc.Op.index_key, inner.code.insts[inner.pc].op);
        const outer = inner.parent.?;
        try std.testing.expectEqual(bc.Op.call, outer.code.insts[outer.pc].op);
    };
}

test "SSA kills a loaded value on a possible alias and forwards an exact store" {
    if (!bc.supported) return error.SkipZigTest;
    const rt = @import("vm.zig");
    var vm = try rt.Engine.init(std.testing.allocator, .{ .jit = .baseline });
    defer vm.deinit();
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const graph = try trained(arena.allocator(), &vm,
        \\function change(a,b){const old=a.x;b.x=3;return old+a.x+b.x}
        \\function top(a,b){return change(a,b)}
        \\top({x:1},{x:2});top
    ) orelse return error.NoGraph;
    try std.testing.expectEqual(1, graph.writes);
    try std.testing.expectEqual(3, graph.fields);
    try std.testing.expectEqual(1, graph.loads_removed);
    try std.testing.expectEqual(2, graph.guards_removed);
}

test "SSA native spills keep earlier field values across late getter mutations" {
    if (!bc.supported) return error.SkipZigTest;
    const rt = @import("vm.zig");
    var vm = try rt.Engine.init(std.testing.allocator, .{});
    defer vm.deinit();
    const init =
        \\function last(p,i){return p.a[i]+p.x}
        \\function pack(o,p,i){
        \\  const a=o.a,b=o.b,c=o.c,d=o.d,e=o.e,f=o.f,g=o.g,h=o.h;
        \\  const j=o.j,k=o.k,l=o.l,m=o.m,n=o.n,r=o.r,s=o.s,t=o.t;
        \\  return last(p,i)+a+b+c+d+e+f+g+h+j+k+l+m+n+r+s+t;
        \\}
        \\function outer(o,p,i){return pack(o,p,i)}
        \\const obj={a:1,b:2,c:3,d:4,e:5,f:6,g:7,h:8,j:9,k:10,l:11,m:12,n:13,r:14,s:15,t:16};
        \\const input={a:[9],x:5};
        \\let result;
        \\for(let j=0;j<350;j++)result=outer(obj,input,0);
        \\outer
    ;
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const graph = try trained(arena.allocator(), &vm, init) orelse return error.NoGraph;
    try std.testing.expect(graph.slots > @import("jit_inline_lower.zig").registers);
    try std.testing.expect(vm.stats.ssa_hits > 100);
    const frames = vm.stats.reconstructed_frames;
    const changed = try vm.eval(
        \\Object.defineProperty(input,"x",{get(){obj.a=100;obj.t=200;return 10}});
        \\[result,outer(obj,input,0),obj.a,obj.t].join()
    , "late.js");
    try std.testing.expectEqualStrings("150,155,100,200", changed.bytes());
    try std.testing.expectEqual(frames + 2, vm.stats.reconstructed_frames);
}

test "SSA dominating method layout proves unobserved field offsets without pinning a prototype" {
    if (!bc.supported) return error.SkipZigTest;
    const rt = @import("vm.zig");
    var vm = try rt.Engine.init(std.testing.allocator, .{ .jit = .baseline });
    defer vm.deinit();
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const graph = try trained(arena.allocator(), &vm,
        \\function pick(){return this.forward ? this.right : this.left}
        \\function choose(o,a){const k=o.left;return o.pick()+k+a.length+a[1]}
        \\function run(o,a){return choose(o,a)}
        \\const first={forward:true,left:2,right:5};
        \\const second={other:0,left:4,extra:1,forward:false,a:5,b:6,c:7,d:8,right:9};
        \\Object.setPrototypeOf(first,{pick});
        \\Object.setPrototypeOf(second,{pick});
        \\first.pick();run(second,[6,8]);run
    ) orelse return error.NoGraph;
    var shape = false;
    var field = false;
    var array = false;
    for (graph.steps.items) |s| switch (s.op) {
        .property => |p| if (std.mem.eql(u8, p.key, "pick")) {
            shape = !p.check_shape and !p.validated;
        },
        .field => |p| if (std.mem.eql(u8, p.key, "right")) {
            field = !p.check_shape and p.entry.offset == 8 * @sizeOf(bc.Value) and p.entry.embedded() == null;
        },
        .element => array = s.array_proven and !s.checked,
        else => {},
    };
    try std.testing.expect(shape and field and array);
    vm.options.jit = .auto;
    const warm = try vm.eval(
        \\let r;
        \\for(let i=0;i<350;i++)r=run(second,[6,8]);
        \\second.forward=true;
        \\run(second,[6,8])
    , "observed.js");
    try std.testing.expectEqual(@as(f64, 23), warm.asNum());
    try std.testing.expect(vm.stats.ssa_hits > 100);
    const change = try vm.eval(
        \\Object.setPrototypeOf(second,{pick(){return this.right*2}});
        \\Object.defineProperty(second,"right",{get(){return 17}});
        \\run(second,[6,8])
    , "change.js");
    try std.testing.expectEqual(@as(f64, 48), change.asNum());
}

test "SSA forwards verified constructor stores into a callee and retains the allocation" {
    if (!bc.supported) return error.SkipZigTest;
    const rt = @import("vm.zig");
    var vm = try rt.Engine.init(std.testing.allocator, .{ .jit = .baseline });
    defer vm.deinit();
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const graph = try trained(arena.allocator(), &vm,
        \\function Point(x,y){this.x=x;this.y=y}
        \\function sum(p){return p.x+p.y}
        \\function make(s,x){const p=new Point(x,x+1);s.p=p;return sum(p)}
        \\function top(s,x){return make(s,x)}
        \\const s={p:null};
        \\top(s,3);top(s,4);top
    ) orelse return error.NoGraph;
    var instances: usize = 0;
    for (graph.steps.items) |step| {
        if (step.op == .construct) {
            try std.testing.expect(step.op.construct.prototype_guard == null);
            instances += 1;
        }
        try std.testing.expect(step.op != .field);
    }
    try std.testing.expectEqual(1, instances);
    try std.testing.expect(graph.loads_removed >= 2);
}

test "SSA reuses a dominating callee to narrow a nested polymorphic call and a builtin" {
    if (!bc.supported) return error.SkipZigTest;
    const rt = @import("vm.zig");
    var vm = try rt.Engine.init(std.testing.allocator, .{ .jit = .baseline });
    defer vm.deinit();
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const graph = try trained(arena.allocator(), &vm,
        \\function plus(x){return x+2}
        \\function minus(x){return x-1}
        \\function shared(fn,x){return fn(x)}
        \\function pair(fn,x){return Math.abs(fn(x))+Math.abs(shared(fn,x+1))+fn(x+2)}
        \\function top(fn,x){return pair(fn,x)}
        \\shared(minus,1);top(plus,2);top(plus,3);top
    ) orelse return error.NoGraph;
    var checks: usize = 0;
    var reused: usize = 0;
    for (graph.steps.items) |step| switch (step.op) {
        .target, .builtin => checks += 1,
        .verified_call => reused += 1,
        else => {},
    };
    try std.testing.expectEqual(0, graph.alternates);
    try std.testing.expectEqual(4, checks);
    try std.testing.expectEqual(3, reused);
    try std.testing.expectEqual(7, graph.calls);
}

test "SSA constructor checks reuse only a dominating live instance with no intervening prototype write" {
    if (!bc.supported) return error.SkipZigTest;
    const rt = @import("vm.zig");
    var vm = try rt.Engine.init(std.testing.allocator, .{ .jit = .baseline });
    defer vm.deinit();
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const graph = try trained(arena.allocator(), &vm,
        \\function Cell(x){this.x=x}
        \\function pair(s,C,x){s.first=new C(x);return new C(x+1)}
        \\function top(s,C,x){return pair(s,C,x)}
        \\const s={first:null};
        \\top(s,Cell,1);top(s,Cell,2);top
    ) orelse return error.NoGraph;
    var prior: Id = undef;
    var count: usize = 0;
    for (graph.steps.items) |step| {
        if (step.op != .construct) continue;
        try std.testing.expectEqual(prior, step.y);
        prior = step.result;
        count += 1;
    }
    try std.testing.expectEqual(2, count);
}

test "SSA loose and optional null tests prepare the receiver only on object fallthrough" {
    if (!bc.supported) return error.SkipZigTest;
    const rt = @import("vm.zig");
    var vm = try rt.Engine.init(std.testing.allocator, .{ .jit = .baseline });
    defer vm.deinit();
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const graph = try trained(arena.allocator(), &vm,
        \\function examine(s,p,q){s.n=Math.max(0,s.n+1);let a=0;if(p!=null)a=p.x;return a+(q?.x??0)}
        \\function top(s,p,q){return examine(s,p,q)}
        \\const s={n:0}, o={x:2};
        \\top(s,o,o);top(s,null,undefined);top
    ) orelse return error.NoGraph;
    var count: usize = 0;
    for (graph.steps.items, 0..) |step, i| {
        if (step.op != .receiver_test) continue;
        try std.testing.expect(step.branch != null);
        try std.testing.expect(graph.steps.items[i + 2].prepared);
        try std.testing.expectEqual(bc.Op.get, step.before.?.code.insts[step.before.?.pc].op);
        count += 1;
    }
    try std.testing.expectEqual(2, count);
}

test "SSA rotating receivers compare the live prototype of a checked loop input" {
    if (!bc.supported) return error.SkipZigTest;
    const rt = @import("vm.zig");
    var vm = try rt.Engine.init(std.testing.allocator, .{ .jit = .baseline });
    defer vm.deinit();
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const graph = try trained(arena.allocator(), &vm,
        \\function Node(value,next){this.value=value;this.next=next}
        \\const parent={getValue(){return this.value}};
        \\Node.prototype=Object.create(Object.create(parent));
        \\function sum(p){let n=0;while(p!=null){n+=p.getValue();p=p.next}return n}
        \\function top(p){return sum(p)}
        \\const p=new Node(3,new Node(7,null));
        \\top(p);top
    ) orelse return error.NoGraph;
    var proto: Id = undef;
    var loop_started = false;
    for (graph.steps.items) |step| {
        if (step.op == .prototype) {
            try std.testing.expect(!loop_started and graph.sources.items[step.x] == .input);
            proto = step.result;
        }
        if (step.op == .header) loop_started = true;
        if (step.op != .property or step.result != undef) continue;
        try std.testing.expect(step.op.property.path.depth >= 2);
        try std.testing.expect(step.x != step.y and step.y != undef);
        try std.testing.expect(loop_started and step.y == proto);
        try std.testing.expect(graph.sources.items[step.y] == .spill);
        return;
    }
    return error.NoProof;
}

test "SSA metadata shares the fixed view guard through nested calls and forwards the same getter" {
    if (!bc.supported) return error.SkipZigTest;
    const rt = @import("vm.zig");
    var vm = try rt.Engine.init(std.testing.allocator, .{ .jit = .baseline });
    defer vm.deinit();
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const graph = try trained(arena.allocator(), &vm,
        \\function width(v){return v.byteLength+v.length}
        \\function size(v){return v.length+width(v)+v.byteOffset}
        \\function top(v){return size(v)}
        \\top(new Uint32Array(7));top
    ) orelse return error.NoGraph;
    var checks: usize = 0;
    var fields: usize = 0;
    for (graph.steps.items) |step| {
        if (step.op != .metadata) continue;
        if (!step.checked) checks += 1;
        fields += 1;
    }
    try std.testing.expectEqual(1, checks);
    try std.testing.expectEqual(3, fields);
    try std.testing.expect(graph.loads_removed >= 1);
    try std.testing.expect(graph.guards_removed >= 3);
    try std.testing.expect(graph.depth >= 3);
}

test "SSA masks guard full loop invariant numbers and leave the binding out of spill slots" {
    if (!bc.supported) return error.SkipZigTest;
    const rt = @import("vm.zig");
    var vm = try rt.Engine.init(std.testing.allocator, .{ .jit = .baseline });
    defer vm.deinit();
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const graph = try trained(arena.allocator(), &vm,
        \\var MASK=4294967300.75;
        \\function fold(p,s){let n=0;while(p!=null){s.count++;let m=MASK;n+=p.k&m;s.last=m;p=p.next}return n}
        \\function run(p,s){return fold(p,s)}
        \\run({k:6,next:null},{count:0,last:0});run
    ) orelse return error.NoGraph;
    var guarded = false;
    var folded = false;
    for (graph.steps.items) |step| {
        if (step.op == .global and step.op.global.expected != null) {
            try std.testing.expectEqual(V.num(4294967300.75).bits, step.op.global.expected.?);
            try std.testing.expectEqual(undef, step.result);
            guarded = true;
        }
        if (step.op == .arithmetic and step.op.arithmetic == .band) {
            try std.testing.expect(guarded);
            try std.testing.expectEqual(V.num(4294967300.75).bits, graph.sources.items[step.y].literal.bits);
            folded = true;
        }
    }
    try std.testing.expect(folded);
}

test "SSA ineligible roots decline before allocating an input vector" {
    if (!bc.supported) return error.SkipZigTest;
    const rt = @import("vm.zig");
    var vm = try rt.Engine.init(std.testing.allocator, .{ .jit = .baseline });
    defer vm.deinit();
    const value = try vm.eval(
        \\function captured(x){let y=x;return ()=>y}
        \\function invoke(x){return captured(x)}
        \\invoke(7);invoke
    , "ineligible-root.js");
    const code = @import("heap.zig").Object.from(value).functionCode().?;
    for (code.insts, 0..) |site, i| {
        if (site.op != .call) continue;
        const target = site.callTarget() orelse return error.MissingTarget;
        try std.testing.expect(std.mem.findScalar(bool, target.boxed, true) != null);
        var fail = std.testing.FailingAllocator.init(std.testing.allocator, .{ .fail_index = 0 });
        try std.testing.expect(try Graph.analyze(fail.allocator(), code, @intCast(i), site, &vm) == null);
        var wide = site;
        wide.op = .construct;
        wide.e = recovery.max_regs;
        try std.testing.expect(try Graph.analyze(fail.allocator(), code, @intCast(i), wide, &vm) == null);
        try std.testing.expect(!fail.has_induced_failure);
        return;
    }
    return error.MissingCall;
}

test "SSA literal forwarding excludes holes and non-integral indices" {
    if (!bc.supported) return error.SkipZigTest;
    const rt = @import("vm.zig");
    var vm = try rt.Engine.init(std.testing.allocator, .{ .jit = .baseline });
    defer vm.deinit();
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    var graph = try trained(arena.allocator(), &vm,
        \\function pair(x){return [[x,,3],[1,,2]]}
        \\function run(x){return pair(x)}
        \\run(5);run
    ) orelse return error.NoGraph;
    var array_count: usize = 0;
    const zero = try graph.literal(V.num(-0.0));
    for (graph.steps.items) |s| {
        if (s.op != .new_literal) continue;
        const state = s.before.?;
        const site = state.code.insts[state.pc];
        if (site.op != .array or site.c != 3) continue;
        array_count += 1;
        try std.testing.expect(try graph.literalElement(s, zero) != null);
        for ([_]V{ V.int(1), V.num(0.5), V.int(-1), V.int(3), V.nan, V.undef }) |value| {
            const index = try graph.literal(value);
            try std.testing.expect(try graph.literalElement(s, index) == null);
        }
    }
    try std.testing.expectEqual(2, array_count);
}

test "SSA numeric truth and default selection stay in native flags" {
    if (!bc.supported) return error.SkipZigTest;
    const rt = @import("vm.zig");
    var vm = try rt.Engine.init(std.testing.allocator, .{ .jit = .baseline });
    defer vm.deinit();
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const graph = try trained(arena.allocator(), &vm,
        \\function Pair(x,y){this.x=x?x:0;this.y=y?y:10}
        \\function make(s,x,y){s.n++;const q=new Pair(x,y);s.last=q;return !q.y}
        \\function run(s,x,y){return make(s,x,y)}
        \\const s={n:0,last:null};
        \\run(s,-1,2);run(s,0,0);run(s,1,2);run
    ) orelse return error.NoGraph;
    var selections: usize = 0;
    var tests: usize = 0;
    for (graph.steps.items) |s| switch (s.op) {
        .number_select => selections += 1,
        .number_truth => tests += 1,
        else => {},
    };
    try std.testing.expectEqual(2, selections);
    try std.testing.expectEqual(1, tests);
}

test "SSA mask and literal identity form one branch with a single word recovery" {
    if (!bc.supported) return error.SkipZigTest;
    const rt = @import("vm.zig");
    var vm = try rt.Engine.init(std.testing.allocator, .{});
    defer vm.deinit();
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const graph = try trained(arena.allocator(), &vm,
        \\function skip(o){return (o.state&4)!==0 || o.state===2}
        \\function step(o,s){
        \\    s.n=Math.max(0,s.n+1);
        \\    if(skip(o))return 5;
        \\    if(o.state===3)return 7;
        \\    return 9;
        \\}
        \\function run(o,s){return step(o,s)}
        \\const o={state:2},s={n:0};
        \\for(let i=0;i<500;i++){o.state=i&7;run(o,s)}
        \\run
    ) orelse return error.NoGraph;
    var combined: usize = 0;
    for (graph.steps.items) |step| {
        if (step.op != .word_test or step.z == undef) continue;
        try std.testing.expect(step.branch != null);
        try std.testing.expectEqual(bc.Op.band, step.before.?.code.insts[step.before.?.pc].op);
        try std.testing.expect(graph.sources.items[step.z].literal.is(V.int(2)));
        combined += 1;
    }
    try std.testing.expectEqual(1, combined);
}

test "SSA masked predicates retain a pre-conversion recovery point and accept all doubles" {
    if (!bc.supported) return error.SkipZigTest;
    const rt = @import("vm.zig");
    var vm = try rt.Engine.init(std.testing.allocator, .{});
    defer vm.deinit();
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const graph = try trained(arena.allocator(), &vm,
        \\function mask(s,x){s.n=Math.max(0,s.n+1);return (x&4096)!==0}
        \\function top(s,x){return mask(s,x)}
        \\const s={n:0};
        \\for(let i=0;i<400;i++)top(s,i);
        \\top
    ) orelse return error.NoGraph;
    var found = false;
    for (graph.steps.items) |step| {
        if (step.op != .word_test or step.before == null) continue;
        const state = step.before.?;
        try std.testing.expectEqual(bc.Op.band, state.code.insts[state.pc].op);
        try std.testing.expectEqual(1023 + 12, step.mask_exponent);
        found = true;
    }
    try std.testing.expect(found);
    try std.testing.expect(vm.stats.ssa_hits > 300);
    const exits = vm.stats.inline_bailouts;
    const result = try vm.eval(
        \\[top(s,2**63+4096),top(s,-(2**63)),top(s,Infinity),top(s,NaN),s.n].join()
    , "exceptional-words.js");
    try std.testing.expectEqualStrings("true,false,false,false,404", result.bytes());
    try std.testing.expectEqual(exits, vm.stats.inline_bailouts);
}

test "SSA single link sets require distinct live prototype checks and exclude deeper paths" {
    if (!bc.supported) return error.SkipZigTest;
    const rt = @import("vm.zig");
    var vm = try rt.Engine.init(std.testing.allocator, .{ .jit = .baseline });
    defer vm.deinit();
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const graph = try trained(arena.allocator(), &vm,
        \\function read(s,o){s.n++;return o.x+o.y}
        \\function run(s,o){return read(s,o)}
        \\const base={y:1},p={x:2},q={x:3},a={v:1},b={v:2},s={n:0};
        \\Object.setPrototypeOf(p,base);Object.setPrototypeOf(q,base);
        \\Object.setPrototypeOf(a,p);Object.setPrototypeOf(b,q);
        \\run(s,a);run(s,b);run(s,a);run
    ) orelse return error.NoGraph;
    var count: usize = 0;
    for (graph.steps.items) |s| {
        if (s.op != .property) continue;
        const p = s.op.property;
        try std.testing.expectEqual(2, p.alternatives.len);
        try std.testing.expectEqual(std.mem.eql(u8, p.key, "x"), p.singleLinkSet());
        count += 1;
    }
    try std.testing.expectEqual(2, count);
}

test "SSA polymorphic path reuse needs every arm and an unambiguous slot per shape" {
    if (!bc.supported) return error.SkipZigTest;
    const rt = @import("vm.zig");
    var vm = try rt.Engine.init(std.testing.allocator, .{ .jit = .baseline });
    defer vm.deinit();
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const graph = try trained(arena.allocator(), &vm,
        \\function leaf(o){return o.a}
        \\function read(x,y){const u=leaf(x),v=leaf(y);return u+x.b+x.z+x.x+v+y.b+y.z+y.x}
        \\function run(x,y){return read(x,y)}
        \\const base={a:1,b:2,z:3},p={x:10},q={x:20};
        \\Object.setPrototypeOf(p,base);Object.setPrototypeOf(q,base);
        \\const a={t:1},b={k:2},c={t:3};
        \\Object.setPrototypeOf(a,p);Object.setPrototypeOf(b,q);Object.setPrototypeOf(c,q);
        \\run(a,a);run(b,c);run(a,a);run
    ) orelse return error.NoGraph;
    // The shared leaf has feedback from three paths. Neither caller's
    // two-path read of b covers all three. After b succeeds the narrower
    // set proves the common slot for z, then x needs a choice of holder.
    var incomplete: usize = 0;
    var uniform: usize = 0;
    var by_shape: usize = 0;
    var full: usize = 0;
    for (graph.steps.items) |s| {
        if (s.op != .property) continue;
        const p = s.op.property;
        if (std.mem.eql(u8, p.key, "b") and !p.validated and !p.shape_dispatch) incomplete += 1;
        if (std.mem.eql(u8, p.key, "z") and p.validated) uniform += 1;
        if (std.mem.eql(u8, p.key, "x")) {
            if (p.shape_dispatch) by_shape += 1;
            if (p.singleLinkSet()) full += 1;
        }
    }
    try std.testing.expectEqual(2, incomplete);
    try std.testing.expectEqual(2, uniform);
    try std.testing.expectEqual(1, by_shape);
    try std.testing.expectEqual(1, full);
}

test "SSA coalesced loop bindings share disjoint spills and guarded full-precision literals" {
    if (!bc.supported) return error.SkipZigTest;
    const rt = @import("vm.zig");
    var vm = try rt.Engine.init(std.testing.allocator, .{ .jit = .baseline });
    defer vm.deinit();
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const graph = try trained(arena.allocator(), &vm,
        \\var bias=5,mask=4294967300.5;
        \\function left(x){return x+bias+mask}
        \\function right(x){return (x&mask)+bias}
        \\function fold(n){let x=0;while(n>0){if(n&1)x+=left(n);else x+=right(n);n--}return x}
        \\function top(n){return fold(n)}
        \\top(4);top
    ) orelse return error.NoGraph;
    try std.testing.expectEqual(2, graph.aliases.items.len);
    var slots: usize = 0;
    var constants: usize = 0;
    for (graph.aliases.items) |alias| {
        const src = graph.sources.items[alias.id];
        const first = graph.sources.items[alias.source];
        switch (src) {
            .spill => |slot| {
                try std.testing.expectEqual(first.spill, slot);
                slots += 1;
            },
            .literal => |v| {
                try std.testing.expectEqual(V.num(4294967300.5).bits, v.bits);
                try std.testing.expectEqual(first.literal.bits, v.bits);
                constants += 1;
            },
            else => return error.UnexpectedSource,
        }
    }
    try std.testing.expectEqual(1, slots);
    try std.testing.expectEqual(1, constants);
}

test "SSA constructor fields record only numeric proofs that dominate publication" {
    if (!bc.supported) return error.SkipZigTest;
    const rt = @import("vm.zig");
    var vm = try rt.Engine.init(std.testing.allocator, .{ .jit = .baseline });
    defer vm.deinit();
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const graph = try trained(arena.allocator(), &vm,
        \\function Point(x,y,z){this.x=x;this.y=y;this.z=z}
        \\function make(s,x,z){s.n++;return new Point(x*2,x+1,z)}
        \\function outer(s,x,z){return make(s,x,z)}
        \\outer({n:0},4.75,{});outer
    ) orelse return error.NoGraph;
    for (graph.steps.items) |step| {
        if (step.op != .construct) continue;
        try std.testing.expectEqual(3, step.op.construct.program.instance.numbers);
        return;
    }
    return error.NoConstruction;
}

test "SSA loop distinguishes identical names from colliding property effect bits" {
    if (!bc.supported) return error.SkipZigTest;
    const rt = @import("vm.zig");
    var vm = try rt.Engine.init(std.testing.allocator, .{ .jit = .baseline });
    defer vm.deinit();
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    try std.testing.expectEqual(Effects.keyBit("field"), Effects.keyBit("limitValue"));
    const graph = try trained(arena.allocator(), &vm,
        \\var field=3,limitValue=5;
        \\function bump(o){o.field++;return o.field}
        \\function work(o,n){let s=0;while(n>0){s+=limitValue+field;if(n&1)s+=bump(o);n--}return s}
        \\function run(o,n){return work(o,n)}
        \\run({field:1},4);run
    ) orelse return error.NoGraph;
    var inside = false;
    var moved = false;
    var stayed = false;
    for (graph.steps.items) |s| switch (s.op) {
        .header => inside = true,
        .global => |binding| {
            if (std.mem.eql(u8, binding.name, "limitValue")) moved = !inside;
            if (std.mem.eql(u8, binding.name, "field")) stayed = inside;
        },
        else => {},
    };
    try std.testing.expect(moved and stayed);
}

test "SSA loop equality specializes exact bindings independently of the spill budget" {
    if (!bc.supported) return error.SkipZigTest;
    const rt = @import("vm.zig");
    var vm = try rt.Engine.init(std.testing.allocator, .{ .jit = .baseline });
    defer vm.deinit();
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const graph = try trained(arena.allocator(), &vm,
        \\var a=1,b=2,c=3,d=4,e=5,f=6,h=7,z=-0,nan=0/0;
        \\function tally(x,o){
        \\  let s=0;
        \\  while(x>0){
        \\    o.count++;
        \\    if(x==a)s++;if(x==b)s++;if(x==c)s++;if(x==d)s++;if(x==e)s++;
        \\    if(x==f)s++;if(x==h)s++;if(x==z)s++;if(x==nan)s++;x--;
        \\  }
        \\  return s;
        \\}
        \\function run(x,o){return tally(x,o)}
        \\run(8,{count:0});run
    ) orelse return error.NoGraph;
    var header = false;
    var guards: usize = 0;
    var exact: usize = 0;
    var fp: usize = 0;
    for (graph.steps.items) |s| switch (s.op) {
        .header => header = true,
        .global => |binding| {
            try std.testing.expect(!header and binding.expected != null and s.result == undef);
            if (std.mem.eql(u8, binding.name, "z")) try std.testing.expectEqual(V.num(-0.0).bits, binding.expected.?);
            guards += 1;
        },
        .identity => exact += 1,
        .compare => |op| if (op == .eq) {
            fp += 1;
        },
        else => {},
    };
    try std.testing.expectEqual(9, guards);
    try std.testing.expectEqual(7, exact);
    try std.testing.expectEqual(2, fp);
}

test "SSA stale branch bindings stay inside the loop while current bindings move" {
    if (!bc.supported) return error.SkipZigTest;
    const rt = @import("vm.zig");
    var vm = try rt.Engine.init(std.testing.allocator, .{ .jit = .baseline });
    defer vm.deinit();
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const graph = try trained(arena.allocator(), &vm,
        \\var rare=4,common=2;
        \\function work(o,n,flag){
        \\  let s=0;
        \\  while(n>0){o.visits++;s+=common;if(flag===1)s+=rare;n--}
        \\  return s;
        \\}
        \\function run(o,n,flag){return work(o,n,flag)}
        \\const item={visits:0};
        \\run(item,3,1);
        \\Object.defineProperty(globalThis,"added",{value:8});
        \\run(item,3,0);run
    ) orelse return error.NoGraph;
    var inside = false;
    var stale = false;
    var current = false;
    for (graph.steps.items) |s| switch (s.op) {
        .header => inside = true,
        .global => |binding| {
            if (std.mem.eql(u8, binding.name, "rare"))
                stale = inside and binding.cache.epoch != vm.realm.global_epoch;
            if (std.mem.eql(u8, binding.name, "common"))
                current = !inside and binding.cache.epoch == vm.realm.global_epoch;
        },
        else => {},
    };
    try std.testing.expect(stale and current);
}

test "SSA sibling method slots share an input proof only across nonaliasing stores" {
    if (!bc.supported) return error.SkipZigTest;
    const rt = @import("vm.zig");
    const Case = enum { other_key, descriptor, compact };
    for ([_]Case{ .other_key, .descriptor, .compact }) |case| {
        var vm = try rt.Engine.init(std.testing.allocator, .{ .jit = .baseline });
        defer vm.deinit();
        var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
        defer arena.deinit();
        const source = try std.mem.concat(arena.allocator(), u8, &.{
            \\function Node(n,p){this.n=n;this.peer=p;this.next=null}
            ,
            if (case == .compact) "Node.prototype={read:0,count:0,more:null};" else "",
            \\Node.prototype.more=function(){return this.next};
            \\Node.prototype.read=function(){return this.n};
            \\function sum(p,o){
            \\  let s=0;
            \\  while(p!=null){
            \\    const next=p.more();
            ,
            if (case == .other_key) "o.count++;" else "o.read++;",
            \\    s+=p.peer.read()+p.read();
            \\    p=next;
            \\  }
            \\  return s;
            \\}
            \\function run(p,o){return sum(p,o)}
            \\run(new Node(2,new Node(9,null)),{read:0,count:0,more:null});run
        });
        const graph = try trained(arena.allocator(), &vm, source) orelse return error.NoGraph;
        var inside = false;
        var proto: Id = undef;
        var preloads: usize = 0;
        var checks: usize = 0;
        var callees: usize = 0;
        var reused: usize = 0;
        for (graph.steps.items) |s| switch (s.op) {
            .target => if (!inside) {
                callees += 1;
            },
            .verified_call => if (!inside) {
                reused += 1;
            },
            .prototype => {
                try std.testing.expect(!inside and proto == undef);
                proto = s.result;
            },
            .header => inside = true,
            .property => |p| if (std.mem.eql(u8, p.key, "read")) {
                try std.testing.expectEqual(case != .compact, p.path.descriptor);
                if (!inside) {
                    try std.testing.expect(p.validated);
                    preloads += 1;
                }
                if (inside and s.y == proto and proto != undef and s.result == undef) checks += 1;
            },
            else => {},
        };
        try std.testing.expect(proto != undef);
        try std.testing.expectEqual(@as(usize, @intFromBool(case != .compact)), preloads);
        try std.testing.expectEqual(preloads, checks);
        try std.testing.expectEqual(preloads, graph.aliases.items.len);
        try std.testing.expectEqual(preloads, reused);
        try std.testing.expectEqual(2 + preloads, callees); // Entry, more, possibly read.
    }
}

test "SSA single link indexing leaves colliding shape and revision sets on the guarded chain" {
    if (!bc.supported) return error.SkipZigTest;
    const rt = @import("vm.zig");
    var vm = try rt.Engine.init(std.testing.allocator, .{ .jit = .baseline });
    defer vm.deinit();
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const graph = try trained(arena.allocator(), &vm,
        \\function read(s,o){s.n++;return o.key}
        \\function run(s,o){return read(s,o)}
        \\const p={key:1},q={key:2},a={x:1},b={x:2},c={y:3},s={n:0};
        \\Object.setPrototypeOf(a,p);Object.setPrototypeOf(b,q);Object.setPrototypeOf(c,p);
        \\run(s,a);run(s,b);run(s,c);run(s,a);run
    ) orelse return error.NoGraph;
    for (graph.steps.items) |s| {
        if (s.op != .property) continue;
        const p = s.op.property;
        try std.testing.expect(p.singleLinkSet() and p.alternatives.len >= 3);
        const table = try @import("jit_inline_lower.zig").PathTable.plan(arena.allocator(), p);
        try std.testing.expect(table == null);
        return;
    }
    return error.MissingRead;
}

test "SSA descending bounds prove ranges separately from presence and stop before larger offsets" {
    if (!bc.supported) return error.SkipZigTest;
    const rt = @import("vm.zig");
    var vm = try rt.Engine.init(std.testing.allocator, .{ .jit = .baseline });
    defer vm.deinit();
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const graph = try trained(arena.allocator(), &vm,
        \\function low(a,v){return a[1]+v[0]}
        \\function work(o,a,v){o.n++;return a[3]+v[3]+low(a,v)+a[4]+v[4]}
        \\function run(o,a,v){return work(o,a,v)}
        \\run({n:0},[1,2,3,4,5],new Uint8Array(5));run
    ) orelse return error.NoGraph;
    var reads: usize = 0;
    for (graph.steps.items) |s| {
        if (s.op != .element and s.op != .view) continue;
        const index = graph.sources.items[s.y].fixedIndex().?;
        try std.testing.expectEqual(index < 3, s.checked);
        try std.testing.expect(!s.present);
        reads += 1;
    }
    try std.testing.expectEqual(6, reads);
    try std.testing.expectEqual(2, graph.bounds_removed);
}

test "SSA masked index proofs require the entire unsigned range to fit" {
    if (!bc.supported) return error.SkipZigTest;
    const rt = @import("vm.zig");
    var vm = try rt.Engine.init(std.testing.allocator, .{ .jit = .baseline });
    defer vm.deinit();
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const graph = try trained(arena.allocator(), &vm,
        \\function work(o,a,i){
        \\  o.n++;
        \\  return a[7]+a[7&i]+a[i&15]+a[i&2147483648]+a[i>>>61]+a[i>>>32]+a[i];
        \\}
        \\function run(o,a,i){return work(o,a,i)}
        \\run({n:0},[0,1,2,3,4,5,6,7],2);run
    ) orelse return error.NoGraph;
    const expected = [_]bool{ false, true, false, false, true, false, false };
    var count: usize = 0;
    for (graph.steps.items) |s| {
        if (s.op != .element) continue;
        try std.testing.expect(count < expected.len);
        try std.testing.expectEqual(expected[count], s.checked);
        try std.testing.expectEqual(count > 0 and count < 6, s.integral_key);
        try std.testing.expect(!s.present);
        count += 1;
    }
    try std.testing.expectEqual(expected.len, count);
    try std.testing.expectEqual(2, graph.bounds_removed);
}

test "SSA pins keep carried and loaded objects through writes, truth tests, hole insertion and exits" {
    if (!bc.supported) return error.SkipZigTest;
    const rt = @import("vm.zig");
    var vm = try rt.Engine.init(std.testing.allocator, .{});
    defer vm.deinit();
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const g = try trained(arena.allocator(), &vm,
        \\function visit(p,a,v){
        \\  let i=0,r=0;
        \\  while(p!=null){
        \\    const c=p.child;
        \\    p.tag=v;
        \\    c.last=v;
        \\    a[i]=i;
        \\    if(c.flag)r+=p.a+c.b;
        \\    p.count=p.count+1;
        \\    c.count=c.count+1;
        \\    r+=p.d+c.e;
        \\    p=p.next;
        \\    ++i;
        \\  }
        \\  return r;
        \\}
        \\function batch(p,a,v,n){let r;for(let j=0;j<n;j++)r=visit(p,a,v);return r}
        \\function node(next){return {child:{last:null,b:2,flag:"y",count:0,e:3},tag:null,a:1,count:0,d:4,next:next}}
        \\const end=node(null),head=node(end),buf=[1,2],log=[];
        \\log.push(batch(head,buf,{x:5},400));
        \\batch
    ) orelse return error.NoGraph;
    var carried = false;
    var loaded = false;
    var insertion = false;
    for (g.steps.items) |step| switch (step.op) {
        .header => |loop| {
            for (loop.phi) |c| if (g.pinned(c.result) != null) {
                carried = true;
            };
        },
        .field => if (g.pinned(step.result) != null) {
            loaded = true;
        },
        .put_element => insertion = step.insertion != null,
        else => {},
    };
    try std.testing.expect(carried and loaded and insertion);
    try std.testing.expect(vm.stats.ssa_hits > 300);

    // Both old owners require enrollment. Each insertion calls into
    // the runtime with the original contiguous SSA spill layout.
    try vm.collect();
    const hits = vm.stats.ssa_hits;
    const exits = vm.stats.inline_bailouts;
    const filled = vm.stats.indexed_insertions;
    _ = try vm.eval(
        \\const holes=new Array(2);
        \\log.push(batch(head,holes,{x:7},1),holes.join("/"),head.tag.x,end.child.last.x);
    , "pinned-insert.js");
    try std.testing.expect(vm.stats.ssa_hits > hits);
    try std.testing.expectEqual(exits, vm.stats.inline_bailouts);
    try std.testing.expectEqual(filled + 2, vm.stats.indexed_insertions);
    try vm.requestCollection(true);
    try std.testing.expectEqual(14, (try vm.eval("head.child.last.x+end.tag.x", "pinned-survived.js")).asNum());
    const result = try vm.eval(
        \\Object.defineProperty(end.child,"e",{get(){log.push(end.count,end.child.count);return 9}});
        \\log.push(batch(head,buf,{x:8},1),head.count,end.child.last.x);
        \\log.join()
    , "pinned-bailout.js");
    try std.testing.expectEqualStrings("20,20,0/1,7,7,402,402,26,402,8", result.bytes());
    try std.testing.expect(vm.stats.inline_bailouts > exits);
}

test "SSA pinned field storage requires one dominating load across every incoming path" {
    if (!bc.supported) return error.SkipZigTest;
    const rt = @import("vm.zig");
    // The conditional variant skips the first unguarded read on
    // the initial node. The later accesses must still load their base.
    inline for (.{ false, true }) |conditional| {
        var vm = try rt.Engine.init(std.testing.allocator, .{});
        defer vm.deinit();
        var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
        defer arena.deinit();
        const prefix = if (conditional) "if(r!==0)" else "";
        const program =
            \\function step(p,work){
            \\  let r=0;
            \\  while(p!=null){
            \\    const a=p.a;
        ++ prefix ++
            \\    r+=a+p.b;
            \\    p.total=p.total+a;
            \\    if(p.flag)r+=p.c;else r-=p.d;
            \\    p.work=work;
            \\    r+=p.total+p.e;
            \\    p=p.next;
            \\  }
            \\  return r;
            \\}
            \\function batch(p,w,n){let r;for(let j=0;j<n;j++)r=step(p,w);return r}
            \\function node(next,k,on){return {next:next,a:k,b:3,c:4,d:5,e:6,total:0,work:null,flag:on}}
            \\const end=node(null,2,false),head=node(end,1,"go"),log=[];
            \\log.push(batch(head,{v:9},400),head.total,end.total);
            \\batch
        ;
        const g = try trained(arena.allocator(), &vm, program) orelse return error.NoGraph;
        try std.testing.expect(g.receivers[0] != undef);
        try std.testing.expectEqual(!conditional, g.slot_bases[0] != null);
        try std.testing.expect(vm.stats.ssa_hits > 300);
        const exits = vm.stats.inline_bailouts;
        try vm.collect();
        const result = try vm.eval(
            \\Object.defineProperty(end,"e",{get(){log.push(head.total,end.total,this.work.v);return 17}});
            \\log.push(batch(head,{v:33},1),head.work===end.work);
            \\log.join()
        , "slot-base.js");
        try std.testing.expectEqualStrings(if (conditional) "1216,400,800,401,802,33,1230,true" else "1220,400,800,401,802,33,1234,true", result.bytes());
        try std.testing.expectEqual(exits + 1, vm.stats.inline_bailouts);
    }
}

test "SSA joins reuse guarded incoming shapes and retain a nullish arm" {
    if (!bc.supported) return error.SkipZigTest;
    const rt = @import("vm.zig");
    var vm = try rt.Engine.init(std.testing.allocator, .{});
    defer vm.deinit();
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const g = try trained(arena.allocator(), &vm,
        \\function pick(state,a,b,m) {
        \\  state.calls=Math.max(0,state.calls+1);let p=null;
        \\  if(m===1){state.n=Math.max(0,state.n+a.tag);p=a}
        \\  else if(m===2){state.n=state.n+b.tag;p=b}
        \\  if(p==null)return state.n;
        \\  return p.value+state.n;
        \\}
        \\function run(s,a,b,m,n){let v;for(let i=0;i<n;i++)v=pick(s,a,b,m);return v}
        \\const s={n:0,calls:0},a={tag:1,value:40},b={z:0,tag:2,value:20},log=[];
        \\for(let j=0;j<12;j++)run(s,a,b,j%4,1);
        \\for(let j=0;j<4;j++)log.push(run(s,a,b,j,120));
        \\run
    ) orelse return error.NoGraph;
    for (g.steps.items) |step| {
        if (step.op != .field or !std.mem.eql(u8, step.op.field.key, "value")) continue;
        const field = step.op.field;
        try std.testing.expect(field.check_object and !field.check_shape);
        try std.testing.expectEqual(2, field.alternatives.len);
        break;
    } else return error.MissingRead;
    const result = try vm.eval(
        \\Object.defineProperty(b,"value",{get(){log.push("getter",s.n);return 13}});
        \\log.push(run(s,a,b,2,1),run(s,a,b,1,1),s.n,s.calls);
        \\log.join()
    , "joins-reuse-guarded.js");
    try std.testing.expectEqualStrings("9,169,389,369,getter,371,384,412,372,494", result.bytes());
    try std.testing.expect(vm.stats.ssa_hits > 300);
    try std.testing.expect(vm.stats.inline_bailouts == 1);
}

test "SSA joins preserve number and receiver guards proved independently on each edge" {
    if (!bc.supported) return error.SkipZigTest;
    const rt = @import("vm.zig");
    var vm = try rt.Engine.init(std.testing.allocator, .{});
    defer vm.deinit();
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const g = try trained(arena.allocator(), &vm,
        \\function pick(state,a,b,flag) {
        \\  let p,n;
        \\  if(flag){p=a;n=a.v;state.n=Math.max(0,n)}
        \\  else {p=b;n=b.v;state.n=Math.max(1,n)}
        \\  return p.y+n*2;
        \\}
        \\function run(s,a,b,flag,n){let r;for(let i=0;i<n;i++)r=pick(s,a,b,flag);return r}
        \\const s={n:0},a={v:4,y:5},b={z:0,v:6,y:20},log=[];
        \\run(s,a,b,false,2);
        \\log.push(run(s,a,b,true,400),run(s,a,b,false,1),s.n);
        \\run
    ) orelse return error.NoGraph;
    var checked = false;
    var saw_product = false;
    for (g.steps.items) |step| {
        if (step.op == .arithmetic and step.op.arithmetic == .mul) {
            // Both arms checked n at Math.max. The separate p.y
            // operand of the final addition still needs its own guard.
            try std.testing.expectEqual(.number, g.kinds.items[step.x]);
            saw_product = true;
        }
        if (step.op != .field or !std.mem.eql(u8, step.op.field.key, "y")) continue;
        try std.testing.expect(!step.op.field.check_object and !step.op.field.check_shape);
        checked = true;
    }
    try std.testing.expect(checked);
    try std.testing.expect(saw_product);
    const result = try vm.eval(
        \\const alt={v:{valueOf(){log.push("n",s.n);return 3}},y:30};
        \\log.push(run(s,alt,b,true,1),s.n);
        \\log.join()
    , "joins-preserve-number.js");
    try std.testing.expectEqualStrings("13,32,6,n,6,n,3,36,3", result.bytes());
    try std.testing.expect(vm.stats.ssa_hits > 300);
    try std.testing.expect(vm.stats.inline_bailouts == 1);
}

test "SSA joins coalesce the final read of a slot without clobbering a later copy" {
    if (!bc.supported) return error.SkipZigTest;
    const rt = @import("vm.zig");
    var vm = try rt.Engine.init(std.testing.allocator, .{ .jit = .baseline });
    defer vm.deinit();
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const g = try trained(arena.allocator(), &vm,
        \\function pick(o,on){
        \\  const x=o.x,y=o.y;
        \\  let a,b,c;
        \\  if(on){a=x;b=y;c=x}
        \\  else{a=y;b=x;c=y}
        \\  return a+b+c;
        \\}
        \\function front(o,on){return pick(o,on)}
        \\front({x:1,y:2},true);front({x:1,y:2},false);front
    ) orelse return error.NoGraph;
    var reused = false;
    var moved = false;
    for (g.steps.items) |s| {
        if (s.op != .join) continue;
        const j = s.op.join;
        var next: ?*const Edge = j.edges;
        while (next) |edge| : (next = edge.next) {
            if (edge.copy_at != 0) {
                try std.testing.expect(edge.condition == .always and edge.jump_end != 0);
                try std.testing.expect(g.steps.items[edge.copy_at - 1].op.join == j);
                moved = true;
            }
            var written: std.StaticBitSet(256) = .empty;
            for (j.results, edge.slots) |id, src| {
                if (id == undef) continue;
                const dst = g.sources.items[id].spill;
                const source = g.sources.items[src];
                if (source == .spill and src != edge.predicate) {
                    try std.testing.expect(!written.isSet(source.spill));
                    if (source.spill == dst) reused = true;
                }
                written.set(dst);
            }
        }
    }
    try std.testing.expect(reused);
    try std.testing.expect(moved);
}

test "SSA recursive entry bypass requires a repeatable path from the entry guard" {
    if (!bc.supported) return error.SkipZigTest;
    const rt = @import("vm.zig");
    var vm = try rt.Engine.init(std.testing.allocator, .{ .jit = .baseline });
    defer vm.deinit();
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const graph = try trained(arena.allocator(), &vm,
        \\function node(n,o){if(!n)return o.v; return node(n-1,o)+3}
        \\function root(n,o){return node(n,o)}
        \\root(3,{v:4});root
    ) orelse return error.NoGraph;
    try std.testing.expect(graph.recursive_exit);
    try std.testing.expectEqual(1, graph.calls);
    for (graph.steps.items) |s| {
        if (s.op == .exit and s.before == null) break;
    } else return error.MissingEntryExit;
    const effects = try trained(arena.allocator(), &vm,
        \\function visit(n,o,b){if(b)o.x++; if(!n)return o.x; return visit(n-1,o,b)+1}
        \\function wrap(n,o,b){return visit(n,o,b)}
        \\wrap(3,{x:1},true);wrap
    );
    if (effects) |g| try std.testing.expect(!g.recursive_exit);
}

test "SSA constructor proof crosses writable additions except a possible prototype replacement" {
    if (!bc.supported) return error.SkipZigTest;
    const rt = @import("vm.zig");
    var vm = try rt.Engine.init(std.testing.allocator, .{ .jit = .baseline });
    defer vm.deinit();
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const independent = try trained(arena.allocator(), &vm,
        \\function Cell(x){this.x=x}
        \\function make(s,C,x){s.extra=new C(x);return new C(x+1)}
        \\function outer(s,C,x){return make(s,C,x)}
        \\outer({},Cell,1);outer({},Cell,3);outer
    ) orelse return error.NoGraph;
    const alias = try trained(arena.allocator(), &vm,
        \\function Box(x){this.x=x}
        \\function replace(s,C,x){s.prototype=new C(x);return new C(x+1)}
        \\function wrapper(s,C,x){return replace(s,C,x)}
        \\wrapper({},Box,1);wrapper({},Box,3);wrapper
    ) orelse return error.NoGraph;
    for ([_]Graph{ independent, alias }, [_]bool{ true, false }) |graph, reuse| {
        var prior: Id = undef;
        var updates: usize = 0;
        var instances: usize = 0;
        for (graph.steps.items) |s| switch (s.op) {
            .construct => {
                try std.testing.expectEqual(if (reuse) prior else undef, s.y);
                prior = s.result;
                instances += 1;
            },
            .transition => updates += 1,
            else => {},
        };
        try std.testing.expectEqual(2, instances);
        try std.testing.expectEqual(1, updates);
    }
}

test "SSA call operands live across multiple allocations have permanent spill slots" {
    if (!bc.supported) return error.SkipZigTest;
    const rt = @import("vm.zig");
    var vm = try rt.Engine.init(std.testing.allocator, .{ .jit = .baseline });
    defer vm.deinit();
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const graph = try trained(arena.allocator(), &vm,
        \\function build(o,s){let v=o.seed;let a={x:v},b={x:v+2};s.a=a;s.b=b;return o.tail+v}
        \\function top(o,s){return build(o,s)}
        \\top({seed:3,tail:7},{a:null,b:null});top
    ) orelse return error.NoGraph;
    var seed: Id = undef;
    var literals: usize = 0;
    for (graph.steps.items) |s| switch (s.op) {
        .field => |field| if (std.mem.eql(u8, field.key, "seed")) {
            seed = s.result;
        },
        .new_literal => {
            try std.testing.expect(seed != undef);
            try std.testing.expect(graph.sources.items[seed].spill >= registers);
            literals += 1;
        },
        else => {},
    };
    try std.testing.expectEqual(2, literals);
}

test "SSA array copy can supply receiver evidence before a trailing constant read is trained" {
    if (!bc.supported) return error.SkipZigTest;
    const rt = @import("vm.zig");
    var vm = try rt.Engine.init(std.testing.allocator, .{ .jit = .baseline });
    defer vm.deinit();
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const caller = try vm.eval(
        \\function move(src,n){
        \\    const a=src.slice();
        \\    for(let i=0;i<n;i++){
        \\        a.unshift(i);a.copyWithin(1,0,2);a.shift();a.splice(2,1,5);
        \\    }
        \\    return a[2];
        \\}
        \\function run(a,n){return move(a,n)}
        \\run([1,2,3,4],6);run
    , "copy-tail.js");
    const code = @import("heap.zig").Object.from(caller).functionCode().?;
    for (code.insts, 0..) |site, pc| {
        if (site.op != .call) continue;
        const target = site.callTarget() orelse return error.MissingFeedback;
        var count: usize = 0;
        for (target.insts) |ins| {
            if (ins.op != .get or ins.e != 0) continue;
            ins.cache().?.array_access = .unseen;
            count += 1;
        }
        try std.testing.expectEqual(1, count);
        const graph = try Graph.analyze(arena.allocator(), code, @intCast(pc), site, &vm) orelse return error.NoGraph;
        try std.testing.expectEqual(1, graph.elements);
        // The four path reads and their target guards are invariant.
        try std.testing.expect(graph.hoisted >= 8);
        for (graph.steps.items) |step| if (step.op == .element) {
            try std.testing.expect(!step.checked and !step.present and !step.op.element.check_object);
            return;
        };
        return error.MissingElement;
    }
    return error.MissingCall;
}

test "SSA checked preheader receiver proves previous enrollment for later young references" {
    if (!bc.supported) return error.SkipZigTest;
    const rt = @import("vm.zig");
    const Object = @import("heap.zig").Object;
    var vm = try rt.Engine.init(std.testing.allocator, .{});
    defer vm.deinit();
    const owner = try vm.eval(
        \\function store(o,src,v,n){
        \\    o.hold=src;
        \\    for(let i=0;i<n;i++){o.total+=src.amount;o.last=v}
        \\}
        \\function run(o,src,v,n){return store(o,src,v,n)}
        \\let box={hold:null,total:0,last:null},src={amount:1};
        \\for(let i=0;i<400;i++)run(box,src,null,3);
        \\box
    , "barrier-warm.js");
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const graph = try trained(arena.allocator(), &vm, "run") orelse return error.NoGraph;
    var stores: usize = 0;
    for (graph.steps.items) |s| {
        if (s.op != .store) continue;
        try std.testing.expectEqual(if (stores == 0) Field.Barrier.maybe else Field.Barrier.none, s.op.store.barrier);
        stores += 1;
    }
    try std.testing.expectEqual(3, stores);
    try vm.collect();
    try std.testing.expect(Object.from(owner).flags.clean);
    const hits = vm.stats.ssa_hits;
    _ = try vm.eval("run(box,src,{id:42},2)", "barrier-commit.js");
    try std.testing.expect(vm.stats.ssa_hits > hits);
    try std.testing.expect(!Object.from(owner).flags.clean);
    try vm.requestCollection(true);
    try vm.requestCollection(true);
    try std.testing.expectEqual(42, (try vm.eval("box.last.id", "barrier-check.js")).asNum());
}

test "SSA dominating caller loads and code checks supply the preheader through fresh transitions" {
    if (!bc.supported) return error.SkipZigTest;
    const rt = @import("vm.zig");
    var vm = try rt.Engine.init(std.testing.allocator, .{ .jit = .baseline });
    defer vm.deinit();
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const graph = try trained(arena.allocator(), &vm,
        \\function Item(x){this.x=x}
        \\const table={inner:{Ctor:Item}};
        \\function build(n){
        \\  const first=new table.inner.Ctor(1);
        \\  first.extra=2;
        \\  let v=first.x;
        \\  for(let i=0;i<n;i++)v+=new table.inner.Ctor(i).x;
        \\  return v;
        \\}
        \\function run(n){return build(n)}
        \\run(3);run
    ) orelse return error.NoGraph;
    var loads: usize = 0;
    var constructors: usize = 0;
    var entered = false;
    var checks: usize = 0;
    for (graph.steps.items) |s| switch (s.op) {
        .header => entered = true,
        .field, .global => loads += 1,
        .target => {
            try std.testing.expect(!entered);
            checks += 1;
        },
        .construct => constructors += 1,
        else => {},
    };
    try std.testing.expect(entered);
    try std.testing.expectEqual(3, graph.aliases.items.len);
    try std.testing.expectEqual(3, loads);
    try std.testing.expectEqual(2, constructors);
    try std.testing.expectEqual(2, checks);
}

test "SSA only reuses checked identities at a layout stable loop header" {
    if (!bc.supported) return error.SkipZigTest;
    const rt = @import("vm.zig");
    var vm = try rt.Engine.init(std.testing.allocator, .{ .jit = .baseline });
    defer vm.deinit();
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const graph = try trained(arena.allocator(), &vm,
        \\function Node(k){this.k=k;this.next=null}
        \\Node.prototype.read=function(){return this.k};
        \\function walk(node,n){
        \\  let sum=0;
        \\  while(node!=null){
        \\    sum+=node.read();
        \\    if(sum>=n)break;
        \\    node=node.next;
        \\  }
        \\  return sum
        \\}
        \\function run(node,n){return walk(node,n)}
        \\const a=new Node(1);a.next=a;
        \\run(a,200);run
    ) orelse return error.NoGraph;
    const steps = graph.steps.items;
    const i = Graph.checkedHeader(steps) orelse return error.NoCheckedHeader;
    try std.testing.expect(steps[i + 1].op == .receiver_test);
    try std.testing.expect(steps[i + 3].op == .property);
    steps[i].op.header.effects.layout = true;
    try std.testing.expectEqual(null, Graph.checkedHeader(steps));
}

test "SSA expensive rejected candidates get a fresh budget when execution counts grow or feedback resets" {
    if (!bc.supported) return error.SkipZigTest;
    const rt = @import("vm.zig");
    var vm = try rt.Engine.init(std.testing.allocator, .{});
    defer vm.deinit();
    const caller = try vm.eval("function large(x){" ++ (comptime blk: {
        var body: []const u8 = "";
        for (0..48) |_| body = body ++ "x=x+1;";
        break :blk body;
    }) ++
        "return /foo/.test(x)}function run(x){return large(x)}run(1);run", "large-body.js");
    const code = @import("heap.zig").Object.from(caller).functionCode().?;
    const pc: Index = for (code.insts, 0..) |op, i| {
        if (op.op == .call) break @intCast(i);
    } else return error.MissingCall;
    const site = code.insts[pc];
    const target = site.callTarget().?;
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    try std.testing.expect(try Graph.analyze(a, code, pc, site, &vm) == null);
    const initial = target.inline_budget;
    try std.testing.expect(initial != 0);
    // An unproductive repeat in the same range can skip allocation.
    var empty = std.heap.FixedBufferAllocator.init(&.{});
    try std.testing.expect(try Graph.analyze(empty.allocator(), code, pc, site, &vm) == null);
    target.heat = 64;
    try std.testing.expect(try Graph.analyze(a, code, pc, site, &vm) == null);
    try std.testing.expect(target.inline_budget != initial);
    recovery.Retry.clear(target);
    try std.testing.expectEqual(0, target.inline_budget);
}

test "SSA workspace is bounded and executable recovery outlives the next compilation" {
    if (!bc.supported) return error.SkipZigTest;
    const rt = @import("vm.zig");
    var vm = try rt.Engine.init(std.testing.allocator, .{});
    defer vm.deinit();
    _ = try vm.eval(
        \\function plus(o) { o.count+=1; return o.value + Object.keys(o).length; }
        \\function wrap(o,n){let sum=0;for(let i=0;i<n;i++)sum+=plus(o);return sum}
        \\let obj={value:1,count:0};
        \\wrap(obj,1000);
    , "first-graph.js");
    try std.testing.expect(vm.stats.ssa_hits > 100);
    const capacity = vm.inline_scratch.promote(vm.a).queryCapacity();
    try std.testing.expect(capacity > 0 and capacity <= 512 * 1024);
    const hits = vm.stats.ssa_hits;
    _ = try vm.eval(
        \\function read(row) { return row.x*row.y+Object.keys(row).length; }
        \\function mult(row) { return read(row)+read(row); }
        \\for(let i=0;i<500;i++) mult({x:2,y:3});
    , "second-graph.js");
    try std.testing.expect(vm.stats.ssa_hits > hits + 100);
    const bailouts = vm.stats.inline_bailouts;
    const result = try vm.eval(
        \\obj.value={valueOf(){return 5}};
        \\[wrap(obj,2),obj.count].join();
    , "resume-first-graph.js");
    try std.testing.expectEqualStrings("14,1002", result.bytes());
    try std.testing.expect(vm.stats.inline_bailouts > bailouts);
}

test "SSA sibling return arms can reuse a slot after the jump to its merge copies" {
    if (!bc.supported) return error.SkipZigTest;
    const rt = @import("vm.zig");
    var vm = try rt.Engine.init(std.testing.allocator, .{ .jit = .baseline });
    defer vm.deinit();
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const graph = try trained(arena.allocator(), &vm,
        \\function choose(t,o,s){
        \\    s.n=Math.max(s.n+1,1);
        \\    if(t===1)return o.a;
        \\    if(t===2)return o.b;
        \\    if(t===3)return o.c;
        \\    if(t===4)return o.d;
        \\    return o.e;
        \\}
        \\function run(t,o,s){return choose(t,o,s)}
        \\const o={a:11,b:22,c:33,d:44,e:55},s={n:0};
        \\for(let i=0;i<50;i++)run(i%5,o,s);
        \\run
    ) orelse return error.NoGraph;
    var shared: ?u16 = null;
    var n: usize = 0;
    for (graph.steps.items) |s| {
        if (s.op != .field or s.op.field.key.len != 1) continue;
        const key = s.op.field.key[0];
        if (key < 'a' or key > 'd') continue;
        const slot = graph.sources.items[s.result].spill;
        if (shared) |prior| try std.testing.expectEqual(prior, slot);
        shared = slot;
        n += 1;
    }
    try std.testing.expectEqual(4, n);
}

test "SSA preheader shares the receiver tag but keeps a narrower layout test" {
    if (!bc.supported) return error.SkipZigTest;
    const rt = @import("vm.zig");
    var vm = try rt.Engine.init(std.testing.allocator, .{ .jit = .baseline });
    defer vm.deinit();
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const graph = try trained(arena.allocator(), &vm,
        \\function accumulate(row,weights,extra,stats) {
        \\    let total=0;
        \\    for(let i=0;i<weights.length;i++){
        \\        stats.n++;
        \\        total+=row.x*weights[i];
        \\        if(extra)total+=row.y;
        \\        total+=row.z;
        \\    }
        \\    return total;
        \\}
        \\function run(row,w,extra,s){return accumulate(row,w,extra,s)}
        \\const s={n:0},a={x:2,y:7,z:4},b={x:3,q:8,z:5},w=[2,5,7],log=[];
        \\for(let k=0;k<64;k++)run(k%2?a:b,w,k%2===1,s);
        \\run
    ) orelse return error.NoGraph;
    var fields: u8 = 0;
    for (graph.steps.items) |step| {
        if (step.op == .header) break;
        if (step.op != .field or step.op.field.key.len != 1) continue;
        const field = step.op.field;
        switch (field.key[0]) {
            'x' => {
                try std.testing.expect(field.check_object and field.check_shape);
                try std.testing.expectEqual(2, field.shapes.n);
                fields |= 1;
            },
            'y' => {
                try std.testing.expect(!field.check_object and field.check_shape);
                try std.testing.expectEqual(1, field.shapes.n);
                fields |= 2;
            },
            'z' => {
                try std.testing.expect(!field.check_object and !field.check_shape);
                fields |= 4;
            },
            else => {},
        }
    }
    try std.testing.expectEqual(7, fields);
}

test "SSA preheader tests one number per shared field across both arms" {
    if (!bc.supported) return error.SkipZigTest;
    const rt = @import("vm.zig");
    var vm = try rt.Engine.init(std.testing.allocator, .{ .jit = .baseline });
    defer vm.deinit();
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const graph = try trained(arena.allocator(), &vm,
        \\function both(row,labels,s) {
        \\    let sum=0;
        \\    for(let i=0;i<labels.length;i++){
        \\        s.n++;
        \\        if(labels[i]) sum+=row.t.a*3+row.t.b;
        \\        else sum+=row.t.a*2-row.t.b;
        \\    }
        \\    return sum;
        \\}
        \\function run(row,w,s){return both(row,w,s)}
        \\const a={t:{a:2,b:3}},s={n:0},w=[true,false,true],log=[];
        \\for(let k=0;k<64;k++)run(a,w,s);
        \\run
    ) orelse return error.NoGraph;
    var seen = std.StaticBitSet(max_values).empty;
    var values = std.StaticBitSet(max_values).empty;
    for (graph.steps.items) |step| {
        if (step.op == .header) break;
        if (step.op == .field) {
            const key = step.op.field.key;
            if (std.mem.eql(u8, key, "a") or std.mem.eql(u8, key, "b"))
                values.set(step.result);
        }
        if (step.op != .number) continue;
        const id = graph.scheduledSource(step.x);
        try std.testing.expect(!seen.isSet(id));
        seen.set(id);
    }
    try std.testing.expectEqual(2, values.count());
    try std.testing.expect(values.subsetOf(seen));
}

test "SSA caller slot pin requires an unconditional proof and survives young stores" {
    if (!bc.supported) return error.SkipZigTest;
    const rt = @import("vm.zig");
    inline for (.{ false, true }) |conditional| {
        var vm = try rt.Engine.init(std.testing.allocator, .{});
        defer vm.deinit();
        var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
        defer arena.deinit();
        const initial = if (conditional) "if(go)s.current=s.list;else s.current=s.list;" else "s.current=s.list;";
        const program =
            \\function visit(s,w,go){
            \\    let n=0;
        ++ initial ++
            \\    while(s.current!=null){
            \\        let r=s.current;
            \\        s.calls=s.calls+1;
            \\        s.id=r.id;
            \\        s.work=w;
            \\        if (r.flag) s.a=s.a+r.id;
            \\        else s.b=s.b+r.id;
            \\        n+=s.a+s.b+s.total;
            \\        s.current=r.next;
            \\    }
            \\    return n;
            \\}
            \\function batch(s,w,count){let n;for(let i=0;i<count;i++)n=visit(s,w,i&1);return n}
            \\function make(next,id,flag){return {id,next,flag}}
            \\const end=make(null,3,false),head=make(end,1,"go");
            \\const s={list:head,current:null,id:0,calls:0,work:null,a:0,b:0,total:1};
            \\const log=[];
            \\log.push(batch(s,{tag:19},400),s.calls,s.id,s.a,s.b,s.current);
            \\batch
        ;
        const g = try trained(arena.allocator(), &vm, program) orelse return error.NoGraph;

        try std.testing.expectEqual(!conditional, g.entry_slots != null);
        try std.testing.expect(vm.stats.ssa_hits > 300);
        const exits = vm.stats.inline_bailouts;
        try vm.collect();
        const result = try vm.eval(
            \\Object.defineProperty(end,"id",{get(){log.push(s.calls,s.id,s.work.tag,s.current===end);return 9}});
            \\log.push(batch(s,{tag:7},1),s.current,s.a,s.b);
            \\Object.defineProperty(s,"id",{set(v){log.push("set",v,this.calls,this.current===head);throw 73}});
            \\try{batch(s,{tag:10},1)}catch(e){log.push(e)}
            \\log.push(s.a,s.b,s.work.tag);
            \\log.join()
        , "caller-slots.js");
        try std.testing.expectEqualStrings("3199,800,3,400,1200,,802,1,7,true,802,9,7,true,3213,,401,1209,set,1,803,true,73,401,1209,7", result.bytes());
        try std.testing.expect(vm.stats.inline_bailouts > exits);
    }
}

test "SSA integral keys cross calls between dense arrays and fixed views without sharing bounds" {
    if (!bc.supported) return error.SkipZigTest;
    const rt = @import("vm.zig");
    var vm = try rt.Engine.init(std.testing.allocator, .{ .jit = .baseline });
    defer vm.deinit();
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const graph = try trained(arena.allocator(), &vm,
        \\function read(a,k){return a[k]}
        \\function sum(o,k){o.n++;let t=read(o.a,k);o.tag=t;let u=o.b[k];o.n++;return t+u+o.c[k]}
        \\function run(o,k){return sum(o,k)}
        \\let obj={n:0,tag:0,a:[1,2],b:new Uint16Array([3,4]),c:[5,6]};
        \\for(let i=0;i<30;i++)run(obj,i&1);run
    ) orelse return error.NoGraph;
    var count: usize = 0;
    for (graph.steps.items) |s| {
        if (s.op != .element and s.op != .view) continue;
        try std.testing.expectEqual(count == 1, s.op == .view);
        try std.testing.expectEqual(count != 0, s.integral_key);
        try std.testing.expect(!s.checked and !s.present);
        count += 1;
    }
    try std.testing.expectEqual(3, count);
}

test "SSA inlined selectors share both values at one join and respect an intervening write" {
    if (!bc.supported) return error.SkipZigTest;
    const rt = @import("vm.zig");
    const prelude =
        \\function first(){return this.dir ? this.a : this.b}
        \\function last(){return this.dir ? this.b : this.a}
        \\function move(o,p){const x=o.first();
    ;
    const body =
        \\const y=o.last();x.v=y.v;return x.v}
        \\function run(o,p){return move(o,p)}
        \\let o=Object.create({first:first,last:last});
        \\o.dir=true;o.a={v:1};o.b={v:2};
        \\for(let i=0;i<90;i++){o.dir=!o.dir;run(o,{v:i})}run
    ;
    for ([_][]const u8{ prelude ++ body, prelude ++ "o.a=p;" ++ body }, 0..) |program, i| {
        var vm = try rt.Engine.init(std.testing.allocator, .{ .jit = .baseline });
        defer vm.deinit();
        var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
        defer arena.deinit();
        const g = try trained(arena.allocator(), &vm, program) orelse return error.NoGraph;
        var choices: usize = 0;
        var combined: usize = 0;
        for (g.steps.items) |s| switch (s.op) {
            .edge => |e| if (e.condition != .always) {
                choices += 1;
            },
            .join => |j| if (j.results.len == 2 and j.results[0] != undef and j.results[1] != undef) {
                combined += 1;
            },
            else => {},
        };
        try std.testing.expectEqual(1 + i, choices);
        try std.testing.expectEqual(1 - i, combined);
    }
}

test "SSA fixed additions drop consecutive guards only for the exact installed layout" {
    if (!bc.supported) return error.SkipZigTest;
    const rt = @import("vm.zig");
    var vm = try rt.Engine.init(std.testing.allocator, .{ .jit = .baseline });
    defer vm.deinit();
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const g = try trained(arena.allocator(), &vm,
        \\function Box(p){this.start=p}
        \\function fill(s,p){
        \\  s.n++;
        \\  let o=new Box(p);
        \\  o.a=p;o.b=true;o.c=s;o.d=p;o.e=s;o.f=p;o.g=s;o.h=p;o.i=s;
        \\  return o;
        \\}
        \\function run(s,p){return fill(s,p)}
        \\let s={n:0},p={v:3};for(let i=0;i<120;i++)run(s,p);run
    ) orelse return error.NoGraph;
    const Fixed = @import("jit_transition.zig").Fixed;
    var count: usize = 0;
    for (g.steps.items, 0..) |s, i| {
        if (s.op != .transition) continue;
        count += 1;
        const result = Fixed.prepare(g.steps.items, i);
        if (count == shapes.record_capacity or count == 8) {
            // A full inline or external vector needs a new backing store.
            try std.testing.expect(result == null);
            continue;
        }
        const fixed = result orelse return error.ExpectedFixed;
        try std.testing.expectEqual(count + 1, fixed.target.names.len);
        if (count == 1) {
            try std.testing.expect(fixed.guard == .path);
        } else if (count == shapes.record_capacity + 1 or count == 9) {
            try std.testing.expect(fixed.guard == .layout);
        } else {
            try std.testing.expect(fixed.guard == .installed);
            var pair = [2]Step{ g.steps.items[i - 1], s };
            const field = Field{ .key = "a", .entry = .{}, .shapes = .{} };
            pair[0].op.transition.own = &field;
            try std.testing.expect(Fixed.prepare(&pair, 1).?.guard == .layout);
            pair[0].op.transition.own = null;
            pair[0].x = undef;
            try std.testing.expect(Fixed.prepare(&pair, 1).?.guard == .layout);
            pair[0] = .{ .op = .elided };
            try std.testing.expect(Fixed.prepare(&pair, 1).?.guard == .layout);
        }
    }
    try std.testing.expectEqual(9, count);
}

test "SSA repeated reads can share a backing only while no alias can resize it" {
    if (!bc.supported) return error.SkipZigTest;
    const rt = @import("vm.zig");
    inline for (.{ false, true }) |resize| {
        var vm = try rt.Engine.init(std.testing.allocator, .{ .jit = .baseline });
        defer vm.deinit();
        var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
        defer arena.deinit();
        const body = if (resize) "b.push(k);" else "b[1]=k;";
        const graph = try trained(arena.allocator(), &vm, "function pair(a,i,j){return a[i]+a[j]}" ++
            "function walk(a,n,b){let t=0;for(let k=0;k<n;k++){" ++ body ++
            "t+=pair(a,k&3,(k+1)&3)}return t}" ++
            "function top(a,n,b){return walk(a,n,b)}" ++
            "for(let i=0;i<40;i++)top([1,2,3,4],40,[5,6]);top") orelse return error.NoGraph;
        var checks: usize = 0;
        var reads: usize = 0;
        for (graph.steps.items) |step| {
            if (step.backing == null) continue;
            switch (step.op) {
                .dense_guard => checks += 1,
                .element => {
                    try std.testing.expect(checks == 1 and step.array_proven);
                    reads += 1;
                },
                else => return error.UnexpectedBacking,
            }
        }
        try std.testing.expectEqual(@as(usize, if (resize) 0 else 1), checks);
        try std.testing.expectEqual(2 * checks, reads);
    }
}

test "SSA scanned receivers retain field addresses only after the dispatch check" {
    if (!bc.supported) return error.SkipZigTest;
    const rt = @import("vm.zig");
    var vm = try rt.Engine.init(std.testing.allocator, .{ .threshold = 96 });
    defer vm.deinit();
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const graph = try trained(arena.allocator(), &vm,
        \\function A(i){this.n=i;this.a=1;this.b=2;this.c=3;this.d=4}
        \\function B(i){this.n=i;this.b=1}
        \\A.prototype.read=function(){return this.n+this.a+this.b+this.c+this.d};
        \\B.prototype.read=function(){return this.n+this.b};
        \\function sum(list){
        \\    let n=0;
        \\    for(let i=0;i<list.length;i++)n+=list[i].read();
        \\    return n
        \\}
        \\function run(list){return sum(list)}
        \\const list=[],log=[];
        \\for(let i=0;i<46;i++)list.push(i%3?new A(i):new B(i));
        \\for(let i=0;i<360;i++)run(list);
        \\run
    ) orelse return error.NoGraph;
    try std.testing.expect(graph.method.?.by_path);
    var retained = false;
    for (graph.steps.items) |s| {
        if (s.op == .element and graph.pinned(s.result) != null) retained = true;
    }
    try std.testing.expect(retained);
    try std.testing.expect(vm.stats.ssa_method_hits > 1000);
    const result = try vm.eval(
        \\log.push(run(list));
        \\const proto=Object.create(A.prototype);
        \\Object.defineProperty(proto,"read",{get(){log.push(this.n);return B.prototype.read}});
        \\Object.setPrototypeOf(list[22],proto);
        \\log.push(run(list));
        \\delete list[33];
        \\try{run(list)}catch(e){log.push(e.name)}
        \\log.join("|")
    , "scan-replace.js");
    try std.testing.expectEqualStrings("1351|22|1343|22|TypeError", result.bytes());
    try std.testing.expect(vm.stats.reconstructed_frames > 0);
}

test "SSA forwards a pushed value across wrappers only along a straight unmodified path" {
    if (!bc.supported) return error.SkipZigTest;
    const rt = @import("vm.zig");
    inline for (.{ "", "b[0]=42;", "if(x)b[0]=42;", "b.pop();" }, 0..) |between, index| {
        var vm = try rt.Engine.init(std.testing.allocator, .{ .jit = .baseline });
        defer vm.deinit();
        var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
        defer arena.deinit();
        const graph = try trained(arena.allocator(), &vm,
            \\class Stack{add(x){return this.a.push(x)}remove(){return this.a.pop()}}
            \\function pair(s,b,x){s.add(x);
        ++ between ++
            \\return s.remove()}
            \\function top(s,b,x){return pair(s,b,x)}
            \\let s=new Stack();s.a=[];top(s,[1],3);top
        ) orelse return error.NoGraph;
        var forwarded: usize = 0;
        for (graph.steps.items) |step| if (step.op == .resize and step.op.resize == .pop_pushed) {
            try std.testing.expect(step.before.?.parent != null);
            try std.testing.expectEqual(undef, step.result);
            forwarded += 1;
        };
        try std.testing.expectEqual(@as(usize, @intFromBool(index == 0)), forwarded);
    }
}

test "SSA scheduling accounts for folded stores inside a loop" {
    if (!bc.supported) return error.SkipZigTest;
    const rt = @import("vm.zig");
    var vm = try rt.Engine.init(std.testing.allocator, .{ .jit = .baseline });
    defer vm.deinit();
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const graph = try trained(arena.allocator(), &vm,
        \\"use strict";
        \\function Pair(x,y){this.x=x;this.y=y}
        \\function scale(p,k){const r=new Pair(0,0);r.x=p.x*k;r.y=p.y*k;return r}
        \\function total(p,n){let t=0;for(let i=0;i<n;i++)t+=scale(p,i).x;return t}
        \\function run(p,n){return total(p,n)}
        \\run({x:2,y:4},10);run
    ) orelse return error.NoGraph;
    try std.testing.expectEqual(1, graph.loops);
    try std.testing.expect(graph.hoisted > 0);
    for (graph.steps.items) |step| {
        if (step.op == .construct) {
            try std.testing.expect(step.op.construct.prechecked());
            return;
        }
    }
    return error.NoConstruction;
}

test "SSA checks distinct input objects before lifting a field and its arithmetic" {
    if (!bc.supported) return error.SkipZigTest;
    const rt = @import("vm.zig");
    var vm = try rt.Engine.init(std.testing.allocator, .{ .jit = .baseline });
    defer vm.deinit();
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const graph = try trained(arena.allocator(), &vm,
        \\function total(a,b,n){
        \\    let t=0;
        \\    for(let i=0;i<n;i++){a.x=i;t+=b.x*4+b.y/2}
        \\    return t
        \\}
        \\function run(a,b,n){return total(a,b,n)}
        \\run({x:0,y:4},{x:5,y:6},10);run
    ) orelse return error.NoGraph;
    var guarded = false;
    for (graph.steps.items) |step| switch (step.op) {
        .header => break,
        .same_receiver => guarded = step.invert and step.x != step.y,
        .arithmetic => |op| if (op == .mul and guarded) return,
        else => {},
    };
    return error.MissingInvariant;
}

test "SSA loop stores require a matching receiver and a sufficient preheader shape check" {
    if (!bc.supported) return error.SkipZigTest;
    const rt = @import("vm.zig");
    var vm = try rt.Engine.init(std.testing.allocator, .{ .jit = .baseline });
    defer vm.deinit();
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const graph = try trained(arena.allocator(), &vm,
        \\function update(o,other,extra,value) {
        \\    let sum=0;
        \\    for(let i=0;i<5;i++){
        \\        if(extra)o.y=value;
        \\        o.x=i;
        \\        other.z=i;
        \\        sum+=o.bias;
        \\    }
        \\    return sum;
        \\}
        \\function run(o,t,extra,value){return update(o,t,extra,value)}
        \\let a={x:0,y:null,bias:2},b={x:0,q:null,bias:3},t={z:0};
        \\for(let k=0;k<90;k++)run(k%2?a:b,t,k%2===1,null);
        \\run
    ) orelse return error.NoGraph;
    var seen: u8 = 0;
    for (graph.steps.items) |s| {
        if (s.op != .store) continue;
        const field = s.op.store;
        switch (field.key[0]) {
            'x' => {
                try std.testing.expect(!field.check_object and !field.check_shape);
                seen |= 1;
            },
            'y' => {
                try std.testing.expect(!field.check_object and field.check_shape);
                try std.testing.expectEqual(Field.Barrier.maybe, field.barrier);
                seen |= 2;
            },
            'z' => {
                try std.testing.expect(field.check_object and field.check_shape);
                seen |= 4;
            },
            else => {},
        }
    }
    try std.testing.expectEqual(7, seen);
}

test "SSA scan cursors require a unit step from zero and the same checked array" {
    if (!bc.supported) return error.SkipZigTest;
    const rt = @import("vm.zig");
    inline for (.{
        .{ "0", "i++", "q.a", true },
        .{ "1", "i++", "q.a", false },
        .{ "0", "i+=2", "q.a", false },
        .{ "0", "i++", "q.b", false },
    }) |variant| {
        var vm = try rt.Engine.init(std.testing.allocator, .{ .jit = .baseline });
        defer vm.deinit();
        var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
        defer arena.deinit();
        const graph = try trained(arena.allocator(), &vm,
            \\function at(q,i){return q.a[i]}
        ++ "function scan(q){let sum=0;for(let i=" ++ variant[0] ++ ";i<" ++ variant[2] ++ ".length;" ++ variant[1] ++ ")sum+=at(q,i);return sum}\n" ++
            \\function top(q){return scan(q)}
            \\const a=[];for(let i=0;i<80;i++)a.push(i);
            \\for(let i=0;i<10;i++)top({a,b:a.slice()});top
        ) orelse return error.NoGraph;
        var cursor = false;
        var advancing = false;
        for (graph.steps.items) |s| {
            if (s.op == .back and s.op.back.advance_backing) advancing = true;
            if (s.op != .element or !s.at_cursor) continue;
            try std.testing.expect(s.backing != null and s.checked and s.array_proven and !s.present);
            cursor = true;
        }
        try std.testing.expectEqual(variant[3], advancing);
        try std.testing.expectEqual(variant[3], cursor);
    }
}
