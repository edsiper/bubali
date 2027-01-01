//! A decoded, validated WebAssembly module. All section data and function
//! bodies share a lifetime. Instances only hold references to the module.
const std = @import("std");
pub const Name = []const u8;
pub const Raw = u128;
pub const none = std.math.maxInt(u32);
pub const page = 65536;
pub const Version = enum { v2, v3, v8 };
pub const ExceptionMode = enum { unset, legacy, modern };
pub const DecodeError = error{ InvalidModule, OutOfMemory };
pub const Diagnostic = struct {
    offset: usize = 0,
    message: Name = "invalid WebAssembly module",
    function: ?u32 = null,
    buffer: [1024]u8 = undefined,
    pub fn format(d: *Diagnostic, comptime fmt: Name, args: anytype) Name {
        return std.fmt.bufPrint(&d.buffer, fmt, args) catch "invalid WebAssembly module";
    }
};

/// The low seven bits on simple types are their binary encodings. Indexed
/// references and non-null references carry flags outside this range.
pub const Type = enum(u32) {
    unknown = 0,
    i32 = 0x7f,
    i64 = 0x7e,
    f32 = 0x7d,
    f64 = 0x7c,
    v128 = 0x7b,
    funcref = 0x70,
    externref = 0x6f,
    anyref = 0x6e,
    eqref = 0x6d,
    i31ref = 0x6c,
    structref = 0x6b,
    arrayref = 0x6a,
    exnref = 0x69,
    nullref = 0x71,
    nullexternref = 0x72,
    nullfuncref = 0x73,
    nullexnref = 0x74,
    _,
    pub const non_null: u32 = 1 << 31;
    pub const indexed: u32 = 1 << 30;

    pub fn ref(t: Type) bool {
        return t != .unknown and !t.number();
    }
    pub fn number(t: Type) bool {
        return switch (t) {
            .i32, .i64, .f32, .f64, .v128 => true,
            else => false,
        };
    }
    pub fn nullable(t: Type) bool {
        return t.ref() and (@backingInt(t) & non_null) == 0;
    }
    pub fn optional(t: Type) Type {
        return @fromBackingInt(@backingInt(t) & ~non_null);
    }
    pub fn required(t: Type) Type {
        return @fromBackingInt(@backingInt(t) | non_null);
    }
    pub fn typeIndex(t: Type) ?u32 {
        if (@backingInt(t) & indexed == 0) return null;
        return @backingInt(t) & ~(indexed | non_null);
    }
    pub fn index(i: u32) Type {
        return @fromBackingInt(indexed | i);
    }
    pub fn defaultable(t: Type) bool {
        return t.number() or t.nullable();
    }
    pub fn accepts(t: Type, actual: Type) bool {
        if (t == actual or t == .unknown or actual == .unknown) return true;
        if (!t.ref() or !actual.ref() or (!t.nullable() and actual.nullable())) return false;
        const a = actual.optional();
        const e = t.optional();
        if (a == e) return true;
        return switch (e) {
            .funcref => a == .nullfuncref or a.typeIndex() != null,
            .externref => a == .nullexternref,
            .exnref => a == .nullexnref,
            .anyref => a == .nullref or a == .eqref or a == .structref or a == .arrayref or a == .i31ref,
            .eqref => a == .nullref or a == .structref or a == .arrayref or a == .i31ref,
            .i31ref, .structref, .arrayref => a == .nullref,
            else => e.typeIndex() != null and a == .nullfuncref,
        };
    }
};

pub const Field = struct {
    ty: Type,
    packed_bits: u8 = 0,
    mutable: bool = false,
    pub fn bytes(f: Field) u8 {
        return if (f.packed_bits != 0) f.packed_bits / 8 else switch (f.ty) {
            .i32, .f32 => 4,
            .i64, .f64 => 8,
            .v128 => 16,
            else => 0,
        };
    }
};
pub const Group = struct {
    key: Name,
    deps: []const *const Group,
    fingerprint: u64,
    first: u32,
    next: ?*const Group,
    // References inside a recursive group use relative indices in the key.
    // References to earlier groups form a DAG whose edges are stored in deps.
    pub fn eql(x: *const Group, y: *const Group) bool {
        if (x == y) return true;
        if (x.fingerprint != y.fingerprint or x.deps.len != y.deps.len or !std.mem.eql(u8, x.key, y.key)) return false;
        if (x.deps.len == 0) return true;
        return compare(x, y) catch false;
    }
    fn compare(x: *const Group, y: *const Group) !bool {
        const Pair = struct { *const Group, *const Group };
        const a = std.heap.page_allocator;
        var seen: std.AutoHashMapUnmanaged(Pair, void) = .empty;
        defer seen.deinit(a);
        var pairs: std.ArrayList(Pair) = .empty;
        defer pairs.deinit(a);
        try pairs.append(a, .{ x, y });
        while (pairs.pop()) |p| {
            if ((try seen.getOrPut(a, p)).found_existing) continue;
            const l, const r = p;
            if (l == r) continue;
            if (l.fingerprint != r.fingerprint or l.deps.len != r.deps.len or !std.mem.eql(u8, l.key, r.key)) return false;
            for (l.deps, r.deps) |d, e| try pairs.append(a, .{ d, e });
        }
        return true;
    }
};
pub const Signature = struct {
    kind: enum { function, structure, array } = .function,
    fields: []const Field = &.{},
    final: bool = true,
    super: ?u32 = null,
    group: ?*const Group = null,
    position: u32 = 0,
    depth: u32 = 0,
    params: []const Type = &.{},
    results: []const Type = &.{},
    pub fn eql(a: Signature, b: Signature) bool {
        if (a.group != null and b.group != null) return a.position == b.position and a.group.?.eql(b.group.?);
        return std.mem.eql(Type, a.params, b.params) and std.mem.eql(Type, a.results, b.results);
    }
};

pub const Limits = struct {
    min: u64 = 0,
    max: ?u64 = null,
    shared: bool = false,
    wide: bool = false,
    pub fn address(l: Limits) Type {
        return if (l.wide) .i64 else .i32;
    }
    pub fn accepts(expected: Limits, other: Limits, size: u64) bool {
        if (expected.wide != other.wide or expected.shared != other.shared or size < expected.min) return false;
        if (expected.max) |max| return other.max != null and other.max.? <= max;
        return true;
    }
};
pub const GlobalType = struct { ty: Type, mutable: bool };
pub const Global = struct { kind: GlobalType, init: Expr = &.{} };
pub const Table = struct { ty: Type, limits: Limits, init: Expr = &.{} };
pub const Kind = enum(u8) { function, table, memory, global, tag };
pub const Import = struct { module: Name, name: Name, kind: Kind, index: u32, offset: u32 = 0 };
pub const Export = struct { name: Name, kind: Kind, index: u32 };
pub const Custom = struct { name: Name, bytes: Name };
pub const SegmentMode = enum { active, passive, declarative };
pub const Element = struct {
    ty: Type = .funcref,
    mode: SegmentMode = .passive,
    table: u32 = 0,
    offset: Expr = &.{},
    values: []const Expr,
};
pub const Data = struct {
    memory: u32 = 0,
    offset: Expr = &.{},
    bytes: Name,
};

/// Extended instruction families occupy separate opcode ranges. Validation
/// records the operand height before each instruction and resolves branch
/// depths to a destination, a stack height and a result arity.
pub const misc: u16 = 0x100;
pub const vector: u16 = 0x200;
pub const atomic: u16 = 0x400;
pub const gc: u16 = 0x500;
pub const Inst = struct {
    op: u16,
    a: u32 = 0,
    b: u32 = 0,
    imm: u64 = 0,
    sp: u32 = 0,

    // These instructions leave imm free for two persistent stack maps.
    // The high word describes inputs. For a call the low word describes
    // the prefix that survives while the callee owns its arguments.
    pub fn gcPoint(it: Inst) bool {
        return switch (it.op) {
            8, 0x10...0x15, 0x24, 0x40, 0x10f, 0x500, 0x501, 0x506...0x50a => true,
            else => false,
        };
    }
};
pub const Expr = []const Inst;
pub const Label = struct {
    target: u32 = none,
    height: u32,
    arity: u32,
};
pub const Catch = struct {
    start: u32,
    end: u32 = none,
    tag: ?u32 = null,
    label: u32,
    capture: bool,
    caught_local: ?u32 = null,
    delegate: ?u32 = null,
};
/// Each call's immediate points to a persistent list of live operand
/// references. Zero is the end of the list. Local types are in Function.
pub const RefSlot = struct { slot: u32, previous: u32 };
pub const ImportGuard = struct { index: u32, revision: u32 };

pub const Function = struct {
    index: u32 = 0,
    name: ?Name = null,
    offsets: []const u32 = &.{},
    refs: []const RefSlot = &.{},
    handlers: []const Catch = &.{},
    locals: []const Type,
    body: []const Inst,
    labels: []const Label,
    branches: []const u32,
    max_stack: u32,
    heat: u32 = 0,
    attempted: bool = false,
    native: ?[]align(std.heap.page_size_min) u8 = null,
    native_offsets: []const u32 = &.{},
    native_slots: u32 = 0,
    recursive_offset: u32 = none,
    recursive_memo: bool = false,
    import_guards: []const ImportGuard = &.{},
    import_offsets: []const u32 = &.{},
};

pub const Module = struct {
    arena: @import("../arena.zig"),
    version: Version = .v3,
    source: Name,
    module_name: ?Name = null,
    script_id: ?u32 = null,
    types: []const Signature = &.{},
    imports: []const Import = &.{},
    string_constants: ?Name = null,
    string_builtins: []const Name = &.{},
    js_strings: bool = false,
    js_path: bool = false,
    imported: [5]u32 = @splat(0),
    func_types: []const u32 = &.{},
    declared: []bool = &.{},
    functions: []Function = &.{},
    tables: []const Table = &.{},
    memories: []const Limits = &.{},
    globals: []const Global = &.{},
    tags: []const u32 = &.{},
    exports: []const Export = &.{},
    start: ?u32 = null,
    elements: []const Element = &.{},
    data: []const Data = &.{},
    data_count: ?u32 = null,
    custom: []const Custom = &.{},
    vectors: std.ArrayList(Raw) = .empty,
    last_literal: ?*Inst = null,

    pub fn a(m: *Module) std.mem.Allocator {
        return m.arena.allocator();
    }
    pub fn count(m: *const Module, k: Kind) usize {
        return switch (k) {
            .function => m.func_types.len,
            .table => m.tables.len,
            .memory => m.memories.len,
            .global => m.globals.len,
            .tag => m.tags.len,
        };
    }
    pub fn importsOf(m: *const Module, k: Kind) u32 {
        return m.imported[@backingInt(k)];
    }
    pub fn signature(m: *const Module, i: u32) Signature {
        return m.types[m.func_types[i]];
    }
    pub fn abstract(m: *const Module, t: Type) Type {
        if (t.typeIndex()) |i| return switch (m.types[i].kind) {
            .function => .funcref,
            .array => .arrayref,
            .structure => .structref,
        };
        return t.optional();
    }
    pub fn top(m: *const Module, t: Type) Type {
        return switch (m.abstract(t)) {
            .funcref, .nullfuncref => .funcref,
            .externref, .nullexternref => .externref,
            .exnref, .nullexnref => .exnref,
            else => .anyref,
        };
    }
    pub fn accepts(m: *const Module, t: Type, actual: Type) bool {
        return m.matches(t, m, actual);
    }
    pub fn matches(m: *const Module, t: Type, other: *const Module, actual: Type) bool {
        if (t == .unknown or actual == .unknown) return true;
        if (!t.ref() or !actual.ref()) return t == actual;
        if (!t.nullable() and actual.nullable()) return false;
        if (t.typeIndex()) |e| {
            if (actual.typeIndex()) |j| {
                var at = j;
                while (true) {
                    if (m.types[e].eql(other.types[at])) return true;
                    at = other.types[at].super orelse return false;
                }
            }
            return actual.optional() == (if (m.types[e].kind == .function) Type.nullfuncref else Type.nullref);
        }
        return t.optional().accepts(other.abstract(actual));
    }
    pub fn deinit(m: *Module) void {
        if (comptime @import("../bytecode.zig").supported) for (m.functions) |f| if (f.native) |mem| std.posix.munmap(mem);
        const allocator = m.arena.child_allocator;
        m.arena.deinit();
        allocator.destroy(m);
    }
};
