//! Non-moving, tracing heap. Values embedded in native code are immutable
//! literals owned by the program. All other references must be reachable
//! through the VM roots at a safepoint.
const std = @import("std");
const builtin = @import("builtin");
const wasm = @import("wasm/store.zig");
const val = @import("value.zig");
const bc = @import("bytecode.zig");
const V = val.Value;
const Header = val.Header;
const Pool = @import("pool.zig").Pool;
const Budget = @import("heap_budget.zig");
const shapes = @import("shapes.zig");
const Allocator = std.mem.Allocator;
pub const Name = []const u8;
pub const BigInt = struct {
    header: Header,
    value: std.math.big.int.Managed,
    // Small values never resize after publication. Their magnitude
    // shares the pool allocation and has the same lifetime as the value.
    inline_limbs: [5]usize = undefined,
};

pub const Descriptor = struct {
    value: V = V.undef,
    get: V = V.undef,
    set: V = V.undef,
    symbol: V = V.undef,
    writable: bool = true,
    enumerable: bool = true,
    configurable: bool = true,
    accessor: bool = false,
    // Pack both fields beside the attributes to keep descriptors at
    // five words. Even a saturated count exceeds the string length
    // limit (128 MiB at six bytes per prefix).
    metadata: packed struct(u32) {
        /// Prefix count for a lazily materialized bound function name.
        bound_prefixes: u31 = 0,
        changed: bool = false,
    } = .{},

    /// Attributes of a data property held in a callable's inline slots.
    const Attributes = packed struct(u8) {
        writable: bool = false,
        enumerable: bool = false,
        configurable: bool = false,
        changed: bool = false,
        unused: u4 = 0,
    };

    fn attributes(d: Descriptor) ?Attributes {
        if (d.accessor or !d.symbol.is(V.undef) or d.metadata.bound_prefixes != 0) return null;
        return .{ .writable = d.writable, .enumerable = d.enumerable, .configurable = d.configurable, .changed = d.metadata.changed };
    }

    pub fn builtin(value: V) Descriptor {
        return .{ .value = value, .enumerable = false };
    }
    pub fn constant(value: V) Descriptor {
        return .{ .value = value, .enumerable = false, .configurable = false, .writable = false };
    }
};

pub const Closure = struct {
    code: *bc.Code,
    captures: []V,
    lexical_this: V = V.undef,
    // Only arrows capture new.target. Constructors can use this traced
    // slot for the shell's lazily requested instance initializer.
    lexical_target: V = V.undef,
    super_owner: V = V.undef,
    home: V = V.undef,
};
pub const Family = enum {
    instance_initializer,
    worker,
    wasm,
    wasm_function,
    wasm_promising,
    intl,
    intl_static,
    intl_ctor,
    intl_bound,
    temporal,
    temporal_static,
    temporal_ctor,
    shadow,
    wrapped,
    async_array,
    weak,
    decorator,
    resource,
    module_handler,
    host,
    shell_callable,
    global_constructor,
    global,
    console,
    math,
    json,
    constructor,
    object_static,
    object,
    function,
    array_static,
    array,
    string_static,
    string,
    number_static,
    number,
    boolean,
    bigint_static,
    bigint,
    symbol_static,
    symbol,
    callsite,
    error_object,
    iterator,
    async_from_sync,
    iterator_helper,
    collection,
    regexp,
    regexp_legacy,
    date_static,
    date,
    promise_static,
    promise,
    promise_executor,
    promise_resolver,
    promise_handler,
    debugger_unavailable,
    async_hooks,
    fast_api,
    shell_test,
    dom,
    async_resume,
    generator,
    reflect,
    proxy_static,
    buffer,
    buffer_ctor,
    buffer_static,
    typed_array,
    typed_ctor,
    typed_static,
    data_view,
    atomics,
};

pub const Native = struct {
    family: Family,
    // Stable within a snapshot version and builtin configuration. Zero
    // identifies callables created after initialization.
    builtin_id: u16 = 0,
    wasm_index: u32 = 0,
    name: Name,
    data: V = V.undef,
    constructible: bool = false,
    callback: ?@import("vm.zig").HostFunction = null,
    module: ?*@import("module_record.zig").Module = null,
};

pub const Iterator = struct {
    target: V,
    kind: enum { enumerate, values, keys, entries, string, map_keys, map_values, map_entries, set_values, set_entries, regexp, custom },
    index: usize = 0,
    // Custom iterators capture next. A private for-in record can use
    // this traced slot for its receiver when the other holder is the
    // realm's intrinsic Object.prototype.
    next_method: V = V.undef,
    extra: V = V.undef,
    global: bool = false,
    unicode: bool = false,
    async_iter: bool = false,
    sync_adapter: bool = false,
    done: bool = false,
};
pub const Helper = struct {
    kind: enum { map, filter, flatMap, drop, take, chunks, windows, concat, zip, zipKeyed },
    source: V = V.undef,
    callback: V = V.undef,
    inner: V = V.undef,
    index: usize = 0,
    remaining: f64 = 0,
    mode: enum { shortest, longest, strict } = .shortest,
    running: bool = false,
    started: bool = false,
    done: bool = false,
};
pub const Suspension = struct {
    callee: V,
    async_fn: bool,
    args: []V,
    registers: []V,
    pc: bc.Index = 0,
    resume_reg: bc.Index = 0,
    promise: V = V.undef,
    state: enum { start, running, suspended, done } = .start,

    pub fn releaseFrame(g: *Suspension, a: Allocator) void {
        a.free(g.args);
        a.free(g.registers);
        g.args = &.{};
        g.registers = &.{};
    }
};
pub const Promise = struct {
    context: @import("async_hooks.zig").Context = .{},
    state: enum { pending, fulfilled, rejected } = .pending,
    result: V = V.undef,
};
pub const Pattern = struct {
    program: *const @import("pattern.zig").Program,
    unit: ?*bc.Program = null,
    /// Bytecode owns literals. Dynamic objects share a counted arena.
    owner: ?*@import("pattern_cache.zig").Owner = null,
    legacy: bool = true,
    // This storage has the same stable address as the RegExp receiver.
    initial: Properties.Single = .{
        .names = &.{"lastIndex"},
        .desc = .{ .value = V.zero, .enumerable = false, .configurable = false },
    },
};
pub const Collection = @import("ordered_table.zig");
pub const Element = enum(u8) {
    int8,
    uint8,
    uint8_clamped,
    int16,
    uint16,
    int32,
    uint32,
    float16,
    float32,
    float64,
    bigint64,
    biguint64,
    data,
    pub fn size(kind: Element) usize {
        return switch (kind) {
            .int8, .uint8, .uint8_clamped, .data => 1,
            .int16, .uint16, .float16 => 2,
            .int32, .uint32, .float32 => 4,
            .float64, .bigint64, .biguint64 => 8,
        };
    }
    pub fn big(kind: Element) bool {
        return kind == .bigint64 or kind == .biguint64;
    }
};

pub const Buffer = struct {
    bytes: []u8,
    maximum: usize,
    resizable: bool,
    shared: bool,
    block: ?*@import("shared.zig").Block = null,
    detached: bool = false,
    immutable: bool = false,
    wasm_memory: V = V.undef,
    detach_key: V = V.undef,
    mapped: bool = false,
    watch_id: u32 = 0,
    pub fn length(buf: *const Buffer) usize {
        return if (buf.block) |b| (if (buf.resizable) b.size.load(.seq_cst) else buf.maximum) else buf.bytes.len;
    }
};

pub const View = struct {
    buffer: V,
    kind: Element,
    offset: usize,
    /// A null fixed byte count tracks the end of a resizable buffer.
    fixed: ?usize,
    // Valid only for the immutable view metadata selected by direct_kind.
    // Keep the buffer object alive through buffer, never cache its bytes.
    direct_buffer: *Buffer = undefined,
    direct_len: usize = 0,

    pub fn backing(view: View) *Buffer {
        return Object.from(view.buffer).data.buffer;
    }
    pub fn byteLength(view: View) ?usize {
        const buf = view.backing();
        if (buf.detached or view.offset > buf.length()) return null;
        const available = buf.length() - view.offset;
        if (view.fixed) |size| return if (size <= available) size else null;
        return available - available % view.kind.size();
    }
    pub fn length(view: View) usize {
        return (view.byteLength() orelse 0) / view.kind.size();
    }
};

pub const Data = union(enum) {
    wasm_module: *@import("wasm/types.zig").Module,
    wasm_instance: *wasm.Instance,
    wasm_global: wasm.Global,
    wasm_table: wasm.Table,
    wasm_memory: wasm.Memory,
    wasm_tag: wasm.Tag,
    wasm_exception: wasm.Exception,
    wasm_aggregate: wasm.Aggregate,
    wasm_suspending: V,
    wasm_continuation: *@import("wasm/run.zig").Continuation,
    buffer: Buffer,
    view: View,
    resources: struct {
        async_stack: bool,
        disposed: bool = false,
        needs_await: bool = false,
        has_awaited: bool = false,
    },
    module_source: Name,
    namespace: struct { module: *@import("module_record.zig").Module, deferred: bool },
    ordinary,
    eval_env,
    raw_json,
    array,
    arguments,
    error_object,
    callsite,
    async_array: @import("array_async.zig").State,
    worker: usize,
    shadow_realm: *@import("vm.zig").Realm,
    weak_ref: V,
    registry: struct { callback: V, queued: bool = false },
    map: Collection,
    set: Collection,
    weak_map: Collection,
    weak_set: Collection,
    function: Closure,
    native: Native,
    bound: struct { target: V, receiver: V },
    boxed: V,
    iterator: Iterator,
    helper: Helper,
    generator: Suspension,
    regexp: Pattern,
    date: f64,
    intl: @import("intl_options.zig").State,
    temporal: *@import("temporal_types.zig").Record,
    api_object: enum { fast, leaf, external },
    realm_api,
    dom_node,
    access_policy: enum { allow, deny, same_context, security_token, unchecked },
    async_hook: struct { order: u64, active: bool = false },
    promise: Promise,
    capability: struct { promise: V = V.undef, on_value: V = V.undef, on_error: V = V.undef },
    proxy: struct { target: V, handler: V },
};

// Most objects only need a few words of data. Uncommon large payloads
// follow the object in the same allocation. The tag determines the allocation
// size for the lifetime of the object. Both forms have a stable address.
pub const DataKind = std.meta.Tag(Data);
fn extended(kind: DataKind) bool {
    return switch (kind) {
        .buffer, .view, .async_array, .native, .iterator, .helper, .generator, .regexp, .intl, .wasm_global, .wasm_table, .wasm_memory, .wasm_tag, .wasm_exception, .wasm_aggregate, .map, .set, .weak_map, .weak_set, .promise, .capability => true,
        else => false,
    };
}
// All objects share the header through the two-word payload.
// Two-field record literals fit entirely in that prefix. The common
// seven-field representation adds five adjacent values. Ordinary objects
// with private state also carry an indexed list after those fields.
const Pair = struct { object: Object };
const Wide = struct { object: Object, rest: [shapes.record_capacity - shapes.pair_count]V };
const Internal = struct { base: Wide, vector: List = .empty };

// Arrays and internal builtins share the list offset. An array keeps
// its logical length even when a sparse tail has no dense slots.
const List = std.ArrayList(V);
const ArrayStorage = struct {
    owner: *bc.Program = undefined,
    length: u32 = 0,
    elements: Object.Elements = .dynamic,
};
const Indexed = struct { object: Object, vector: List = .empty };
const ShortArray = struct { base: Indexed, local: [shapes.inline_count]V };
const Storage = storage: {
    const info = @typeInfo(Data).@"union";
    var fields: [info.field_names.len]type = undefined;
    for (info.field_names, info.field_types, &fields) |name, T, *field| {
        const kind = @field(DataKind, name);
        field.* = switch (kind) {
            .ordinary => [shapes.pair_count]V,
            .array => ArrayStorage,
            .arguments => u32,
            .function => FunctionData,
            else => if (extended(kind)) *T else T,
        };
    }
    // The last byte before an aligned payload holds the discriminant.
    // Giving the union natural alignment would leave seven unused bytes
    // beside that tag on 64-bit hosts. Object provides the alignment.
    if (@sizeOf(usize) == 8)
        break :storage @Union(.auto, DataKind, info.field_names, &fields, &@splat(.{ .@"align" = 1 }));
    break :storage @Union(.auto, DataKind, info.field_names, &fields, &@splat(.{}));
};
const Extended = struct { base: Indexed, extra: Data };
// Collections and promise records are larger than the payload but
// much smaller than the largest native state in Extended.
const Extra = union {
    map: Collection,
    set: Collection,
    weak_map: Collection,
    weak_set: Collection,
    promise: @FieldType(Data, "promise"),
    capability: @FieldType(Data, "capability"),
};
const Auxiliary = struct { base: Indexed, extra: Extra };

fn auxiliary(kind: DataKind) bool {
    return switch (kind) {
        .map, .set, .weak_map, .weak_set, .promise, .capability => true,
        else => false,
    };
}
const IteratorRecord = struct { base: Indexed, iterator: Iterator };

test "object storage preserves natural payload alignment" {
    const info = @typeInfo(Storage).@"union";
    inline for (info.field_names, info.field_types) |name, T| {
        if (@sizeOf(T) > 0) {
            const offset = Object.payloadOffset(@field(DataKind, name));
            try std.testing.expect(@alignOf(Object) >= @alignOf(T));
            try std.testing.expectEqual(0, offset % @alignOf(T));
        }
    }
}

/// Bound functions keep their target and receiver in the normal payload.
/// The argument vector stays at the same offset used by both JIT backends.
const BoundRecord = struct {
    base: Indexed,
    initial: Properties.Store,
    fields: [2]V,
};

/// Native callbacks have no lexical environment. Keep their two default
/// properties with the callback, including on short-lived promise handlers.
const NativeRecord = struct {
    base: Indexed,
    native: Native,
    initial: Properties.Store,
    fields: [2]V,
};

// Put the code and capture slice directly in the object. The remaining
// fields live in the same non-moving allocation as the closure.
pub const ClosureContext = struct { captures: []V = undefined, lexical_this: V, lexical_target: V, super_owner: V, home: V };
const FunctionData = struct { code: *bc.Code, context: *ClosureContext };

/// A closure and its initial properties live for the same lifetime. Most
/// closures never change them, so keep one word for the length, name and
/// prototype, and attribute bytes in the store. The names are constants.
/// A later structural edit migrates to a normal dictionary of descriptors.
const FunctionRecord = struct {
    base: Indexed,
    context: ClosureContext,
    initial: Properties.Store,
    fields: [3]V,
    local: [4]V,

    fn from(obj: *Object) *FunctionRecord {
        std.debug.assert(obj.data == .function);
        return @fieldParentPtr("base", obj.indexed());
    }
};

/// The layout field guarantees ordinary writable, enumerable, configurable
/// data slots. Objects with custom data attributes can retain the same
/// immutable keys separately, without exposing mutable descriptors as
/// unguarded slots. Deletion and later additions use an ordered dictionary.
pub const Properties = struct {
    const Dictionary = std.StringArrayHashMapUnmanaged(Descriptor);
    // Symbols and accessors cannot occupy plain value slots. A short
    // ordered descriptor list avoids creating a hash index or retaining
    // unique symbol names in the engine-wide shape table.
    const Small = std.MultiArrayList(struct { key: Name, descriptor: Descriptor });
    const small_limit = 20;

    /// A single initial descriptor may be embedded in the payload or
    /// independently owned by this object. Structural changes go
    /// through Object.dictionaryStorage, which invalidates slot guards.
    const Single = struct {
        names: *const [1]Name,
        desc: Descriptor,
        store: Store = undefined,

        fn install(one: *Single, owned: bool) *Store {
            one.store = .{ .single = .{ .record = one, .owned = owned } };
            return &one.store;
        }
    };

    /// Every compact callable starts with two data properties in order,
    /// length and name. An accessor or key change ends this representation.
    pub const Callable = struct {
        names: [*]const Name,
        fields: [*]V,
        attributes: [5]Descriptor.Attributes,
        count: u8,
        // Only the name slot can have a pending prefix.
        bound_prefixes: u31 = 0,

        // Sloppy functions also own two null constants. Nothing can change
        // a non-configurable, read-only property, so all of them share one.
        var restricted: V = V.nil;

        pub fn slot(record: *const Callable, i: usize) *V {
            std.debug.assert(i < record.count);
            if (record.count < 5 or i < 2) return &record.fields[i];
            return if (i == 4) &record.fields[2] else &restricted;
        }

        fn at(record: *const Callable, i: usize) Descriptor {
            const bits = record.attributes[i];
            return .{
                .value = record.slot(i).*,
                .writable = bits.writable,
                .enumerable = bits.enumerable,
                .configurable = bits.configurable,
                .metadata = .{ .changed = bits.changed, .bound_prefixes = if (i == 1) record.bound_prefixes else 0 },
            };
        }

        fn replace(record: *Callable, i: usize, desc: Descriptor) bool {
            const bits = desc.attributes() orelse return false;
            const place = record.slot(i);
            if (place == &restricted) {
                if (!desc.value.is(V.nil) or desc.writable or desc.configurable) return false;
            } else place.* = desc.value;
            if (i == 1) record.bound_prefixes = 0;
            record.attributes[i] = bits;
            return true;
        }

        fn live(record: *const Callable) []const V {
            return record.fields[0..@min(record.count, 3)];
        }
    };

    /// Shared by the two literal instructions and every unread record
    /// they produce. Once a record needs the array, create subsequent
    /// arrays eagerly. Earlier records still have independent identities.
    pub const ArrayField = struct {
        pc: bc.Index,
        index: u8,
        code: ?*bc.Code = null,
        layout: *shapes.Layout = undefined,
        accessed: bool = false,
    };

    pub const Store = union(enum) {
        single: struct { record: *Single, owned: bool },
        function: Callable,
        array_field: ArrayField,
        described: struct { keys: *shapes.Layout, fields: []Descriptor },
        /// Fixed descriptors whose names outlive the object. The fields
        /// follow this store in the same allocation.
        record: struct { names: []const Name, fields: [*]Descriptor },
        compact: Small,
        map: Dictionary,

        fn keys(s: *const Store) []const Name {
            return switch (s.*) {
                .single => |one| one.record.names,
                .function => |record| record.names[0..record.count],
                .array_field => |field| field.layout.names,
                .described => |record| record.keys.names,
                .record => |record| record.names,
                .compact => |record| record.items(.key),
                .map => |*map| map.keys(),
            };
        }
        /// Callables and deferred literals keep their values in the
        /// object. Use Properties.at to inspect their descriptors.
        pub fn values(s: *Store) []Descriptor {
            return switch (s.*) {
                .single => |one| @as(*[1]Descriptor, @ptrCast(&one.record.desc)),
                .function, .array_field => unreachable,
                .described => |record| record.fields,
                .record => |record| record.fields[0..record.names.len],
                .compact => |record| record.items(.descriptor),
                .map => |*map| map.values(),
            };
        }
        fn getIndex(s: *const Store, name: Name) ?usize {
            return switch (s.*) {
                .single => |one| if (std.mem.eql(u8, one.record.names[0], name)) 0 else null,
                .function, .compact, .record => blk: {
                    for (s.keys(), 0..) |key, i| if (std.mem.eql(u8, key, name)) break :blk i;
                    break :blk null;
                },
                .described => |record| record.keys.find(name),
                .array_field => |field| field.layout.find(name),
                .map => |*map| map.getIndex(name),
            };
        }
        fn getPtr(s: *Store, name: Name) ?*Descriptor {
            return switch (s.*) {
                .single => |one| if (std.mem.eql(u8, one.record.names[0], name)) &one.record.desc else null,
                .function, .array_field => null,
                .described => |record| &record.fields[record.keys.find(name) orelse return null],
                .record => |record| &record.fields[s.getIndex(name) orelse return null],
                .compact => |record| &record.items(.descriptor)[s.getIndex(name) orelse return null],
                .map => |*map| map.getPtr(name),
            };
        }
    };
    layout: ?*shapes.Layout = null,
    storage: extern union { slots: [*]V, dict: ?*Store } = .{ .dict = null },

    /// All fields have shared names in insertion order. The layout here
    /// alone does not imply writable properties or contiguous values.
    pub fn sharedKeys(p: *const Properties) ?*shapes.Layout {
        if (p.layout) |layout| return layout;
        const store = p.storage.dict orelse return null;
        return if (store.* == .described) store.described.keys else null;
    }

    pub fn compactRecord(p: *const Properties) ?*Small {
        if (p.layout != null) return null;
        const store = p.storage.dict orelse return null;
        return if (store.* == .compact) &store.compact else null;
    }

    pub fn fast(p: *const Properties) bool {
        return p.layout != null or p.storage.dict == null or p.storage.dict.?.* != .map;
    }

    fn appendDescriptor(p: *Properties, a: Allocator, name: Name, desc: Descriptor) !void {
        std.debug.assert(p.count() < small_limit and !p.contains(name));
        if (p.compactRecord()) |record| {
            try record.ensureUnusedCapacity(a, 1);
            const key = try a.dupe(u8, name);
            record.appendAssumeCapacity(.{ .key = key, .descriptor = desc });
            return;
        }
        const store = try a.create(Store);
        store.* = .{ .compact = .empty };
        errdefer freeDict(store, a);
        try store.compact.ensureTotalCapacity(a, p.count() + 1);
        for (p.keys(), 0..) |key, i| {
            store.compact.appendAssumeCapacity(.{ .key = try a.dupe(u8, key), .descriptor = p.at(i) });
        }
        store.compact.appendAssumeCapacity(.{ .key = try a.dupe(u8, name), .descriptor = desc });
        p.deinit(a);
        p.* = .{ .storage = .{ .dict = store } };
    }

    pub fn descriptions(p: *const Properties) ?[]Descriptor {
        if (p.layout != null) return null;
        const store = p.storage.dict orelse return null;
        return if (store.* == .described) store.described.fields else null;
    }

    pub fn keys(p: *const Properties) []const Name {
        if (p.layout) |layout| return layout.names;
        return if (p.storage.dict) |dict| dict.keys() else &.{};
    }
    pub fn count(p: *const Properties) usize {
        return p.keys().len;
    }
    pub fn getIndex(p: *const Properties, name: Name) ?usize {
        if (p.layout) |layout| return layout.find(name);
        return if (p.storage.dict) |dict| dict.getIndex(name) else null;
    }
    pub fn contains(p: *const Properties, name: Name) bool {
        return p.getIndex(name) != null;
    }
    pub fn get(p: *const Properties, name: Name) ?Descriptor {
        if (p.layout) |layout| {
            const i = layout.find(name) orelse return null;
            return .{ .value = p.storage.slots[i] };
        }
        const store = p.storage.dict orelse return null;
        return switch (store.*) {
            .function, .array_field => p.at(store.getIndex(name) orelse return null),
            else => (store.getPtr(name) orelse return null).*,
        };
    }
    pub fn callable(p: *const Properties) ?*Callable {
        if (p.layout != null) return null;
        const store = p.storage.dict orelse return null;
        return if (store.* == .function) &store.function else null;
    }
    /// Change an existing property without moving it. This can fail only for
    /// a callable's compact slots, which hold plain data properties.
    pub fn replace(p: *const Properties, name: Name, desc: Descriptor) bool {
        if (p.callable()) |record| return record.replace(p.getIndex(name) orelse return false, desc);
        const d = p.descriptorPtr(name) orelse return false;
        d.* = desc;
        return true;
    }
    pub fn at(p: *const Properties, i: usize) Descriptor {
        if (p.layout != null) return .{ .value = p.storage.slots[i] };
        const store = p.storage.dict.?;
        return switch (store.*) {
            .function => |*record| record.at(i),
            .array_field => blk: {
                // Only an embedded property store can have this tag.
                // objects.own resolves V.empty before exposing a value.
                const obj: *Object = @fieldParentPtr("props", @constCast(p));
                break :blk .{ .value = obj.inlineSlots()[i] };
            },
            else => store.values()[i],
        };
    }
    /// Compact slots, including a callable's, have no mutable descriptor.
    pub fn descriptorPtr(p: *const Properties, name: Name) ?*Descriptor {
        if (p.layout != null) return null;
        return if (p.storage.dict) |dict| dict.getPtr(name) else null;
    }
    pub fn valuePtr(p: *const Properties, name: Name, write: bool) ?*V {
        if (p.layout) |layout| return &p.storage.slots[layout.find(name) orelse return null];
        if (p.callable()) |record| {
            const i = p.getIndex(name) orelse return null;
            if (i == 1 and record.bound_prefixes != 0) return null;
            const slot = record.slot(i);
            // The constructor fast paths only accept initialized fields.
            return if ((write and !record.attributes[i].writable) or slot.is(V.empty)) null else slot;
        }
        const d = p.descriptorPtr(name) orelse return null;
        return if (d.accessor or (write and !d.writable) or d.value.is(V.empty)) null else &d.value;
    }

    fn addSlot(p: *Properties, a: Allocator, next: *shapes.Layout, value: V) !void {
        const layout = p.layout.?;
        const i = layout.names.len;
        // In-object additions always have space until the inline slots
        // fill up. External layouts can start at zero capacity.
        if (i == layout.capacity()) {
            const expanded = try a.alloc(V, next.capacity());
            if (i != 0) {
                @memcpy(expanded[0..i], p.storage.slots[0..i]);
                if (!shapes.inlineSlots(layout.id)) a.free(p.storage.slots[0..i]);
            }
            p.storage.slots = expanded.ptr;
        }
        p.storage.slots[i] = value;
        p.layout = next;
    }

    const record_fields = std.mem.alignForward(usize, @sizeOf(Store), @alignOf(Descriptor));
    fn recordBytes(n: usize) usize {
        return record_fields + n * @sizeOf(Descriptor);
    }

    // Both a fixed-name record and a described layout know their exact
    // width. Keep the descriptors adjacent to their owner until an edit
    // moves them to a dictionary.
    fn allocateFields(a: Allocator, n: usize) !struct { *Store, []Descriptor } {
        const bytes = try a.alignedAlloc(u8, .of(Store), recordBytes(n));
        const fields: [*]Descriptor = @ptrCast(@alignCast(bytes.ptr + record_fields));
        return .{ @ptrCast(bytes.ptr), fields[0..n] };
    }

    fn freeDict(store: *Store, a: Allocator) void {
        switch (store.*) {
            .single => |one| {
                if (one.owned) a.destroy(one.record);
                return;
            },
            .function, .array_field => return,
            .described, .record => {
                const n = store.keys().len;
                const start: [*]align(@alignOf(Store)) u8 = @ptrCast(store);
                a.free(start[0..recordBytes(n)]);
                return;
            },
            .compact => |*record| {
                for (record.items(.key)) |key| a.free(key);
                record.deinit(a);
            },
            .map => |*map| {
                for (map.keys()) |key| a.free(key);
                map.deinit(a);
            },
        }
        a.destroy(store);
    }
    fn deinit(p: *Properties, a: Allocator) void {
        if (p.layout) |layout| {
            if (!shapes.inlineSlots(layout.id) and layout.names.len != 0)
                a.free(p.storage.slots[0..layout.capacity()]);
        } else if (p.storage.dict) |dict| freeDict(dict, a);
    }
    fn dictionaryStorage(p: *Properties, a: Allocator) !*Dictionary {
        if (p.layout == null) if (p.storage.dict) |store| {
            if (store.* == .map) return &store.map;
        };
        const store = try a.create(Store);
        store.* = .{ .map = .empty };
        errdefer freeDict(store, a);
        const dict = &store.map;
        if (p.layout) |layout| {
            try dict.ensureTotalCapacity(a, layout.names.len);
            for (layout.names, 0..) |name, i| {
                const key = try a.dupe(u8, name);
                dict.putAssumeCapacityNoClobber(key, .{ .value = p.storage.slots[i] });
            }
            p.deinit(a);
        } else if (p.storage.dict) |initial| {
            const names = initial.keys();
            try dict.ensureTotalCapacity(a, names.len);
            for (names, 0..) |name, i| {
                const key = try a.dupe(u8, name);
                dict.putAssumeCapacityNoClobber(key, p.at(i));
            }
            if (initial.* == .single and !initial.single.owned) initial.single.record.desc = .{} else freeDict(initial, a);
        }
        p.* = .{ .storage = .{ .dict = store } };
        return dict;
    }
};

/// All realms of an engine share one remembered set. The first write
/// to an old owner records it once. Keep this list outside the objects so
/// short-lived records do not each need a link. A failed growth request
/// falls back to scanning dirty old objects at the next minor collection.
pub const Remembered = struct {
    allocator: Allocator,
    owners: std.ArrayList(*Object) = .empty,
    overflow: bool = false,

    // A few writes to a very large vector should not require a scan
    // of its entire initialized prefix. Keep half-open ranges of indices
    // so growth can move the vector and sequential writes share an entry.
    // No entry keeps an array alive across a major collection.
    indices: std.ArrayList(IndexWrite) = .empty,

    const IndexWrite = struct { array: *Object, first: u32, end: u32 };
    const max_indices = 512;

    fn recordIndex(set: *Remembered, array: *Object, index: u32) bool {
        std.debug.assert(index < std.math.maxInt(u32));
        if (set.indices.items.len != 0) {
            const last = &set.indices.items[set.indices.items.len - 1];
            if (last.array == array and index <= last.end and index + 1 >= last.first) {
                last.first = @min(last.first, index);
                last.end = @max(last.end, index + 1);
                return true;
            }
        }
        if (set.overflow or set.indices.items.len >= max_indices) return false;
        set.indices.append(set.allocator, .{ .array = array, .first = index, .end = index + 1 }) catch return false;
        return true;
    }

    fn traceIndices(set: *Remembered, heap: *Heap) !void {
        var keep: usize = 0;
        for (set.indices.items) |entry| {
            const array = entry.array;
            // A structural change or a full list upgrades the owner to
            // a regular scan. Do this before rescanOwner resets clean.
            if (!array.flags.clean) continue;
            std.debug.assert(array.header.old and array.data == .array);
            const items = array.itemSlice();
            if (entry.first >= items.len) continue;
            try heap.markAll(items[entry.first..@min(entry.end, items.len)]);
            // An aging collection may leave a child in the nursery.
            if (heap.age_survivors) {
                set.indices.items[keep] = entry;
                keep += 1;
            }
        }
        set.indices.items.len = keep;
    }

    fn record(set: *Remembered, obj: *Object) void {
        if (set.overflow) return;
        set.owners.append(set.allocator, obj) catch {
            set.overflow = true;
        };
    }

    pub fn deinit(set: *Remembered) void {
        set.owners.deinit(set.allocator);
        set.indices.deinit(set.allocator);
    }
};

pub const Object = struct {
    header: Header = .{ .kind = .object },
    realm: ?*@import("vm.zig").Realm = null,
    proto: V,
    // Old objects with untracked internal state stay in the scan list.
    // Old plain records and arrays join on the first write.
    flags: Flags = .{},
    shape: u32 = shapes.dictionary,
    props: Properties = .{},
    // Native property guards read the watched bit from the first byte.
    array_flags: packed struct(u16) {
        length_writable: bool = true,
        joining: bool = false,
        sealed: bool = false,
        frozen: bool = false,
        watched: bool = false,
        intrinsic_prototype: bool = false,
        profile: ElementProfile = .smi,
        sparse_indices: bool = false,
        // Filling a gap or truncating the array preserves holey feedback.
        // Missing values still have explicit V.empty slots.
        had_holes: bool = false,
        console: enum(u2) { none, root, context } = .none,
        initial_dense: bool = false,
        fresh_batch: bool = false,
        // Frozen, shared and guarded numeric arrays require a runtime write.
        store_barrier: bool = false,
        reserved: u1 = 0,
    } = .{},
    // Keep the tag at the end of the byte fields and the payload aligned.
    data: Storage,

    pub const Flags = packed struct(u8) {
        html_dda: bool = false,
        clean: bool = false,
        extensible: bool = true,
        reserved: u1 = 0,
        direct_kind: u4 = @backingInt(bc.Indexed.dense),
    };
    pub const kind_shift = @bitOffsetOf(Flags, "direct_kind");
    pub fn flagMask(comptime field: []const u8) u8 {
        comptime std.debug.assert(@FieldType(Flags, field) == bool);
        return 1 << @bitOffsetOf(Flags, field);
    }

    pub inline fn lengthOffset() u32 {
        return payloadOffset(.array) + @offsetOf(ArrayStorage, "length");
    }

    pub inline fn elementsOffset() u32 {
        return payloadOffset(.array) + @offsetOf(ArrayStorage, "elements");
    }

    pub inline fn directKind(self: *const Object) bc.Indexed {
        return @fromBackingInt(@intCast(self.flags.direct_kind));
    }

    pub inline fn elementStorage(self: *const Object) Elements {
        return if (self.data == .array) self.data.array.elements else .dynamic;
    }

    /// Only array and arguments objects have an indexed range. For
    /// arguments this is the initial range, independent of later writes
    /// to the ordinary length property.
    pub inline fn indexedLength(self: *const Object) u32 {
        return switch (self.data) {
            .array => |array| array.length,
            .arguments => |n| n,
            else => 0,
        };
    }

    pub const Elements = enum(u8) { dynamic, embedded, constants, numeric_constants, numeric_inline };

    /// Lower bound on the widest kind seen during a bulk move. Ordinary
    /// element writes can widen it further. Always check values before
    /// specializing machine code since these are tagged slots.
    pub const ElementProfile = enum(u2) {
        smi,
        double,
        object,
        dictionary,

        pub fn include(kind: ElementProfile, v: V) ElementProfile {
            if (kind == .object or kind == .dictionary or v.is(V.empty)) return kind;
            if (v.is(V.undef)) return .double;
            if (!v.isNumber()) return .object;
            return if (kind == .double or !v.isSmallInteger()) .double else .smi;
        }

        pub fn observe(kind: ElementProfile, items: []const V) ElementProfile {
            var result = kind;
            for (items) |v| {
                result = result.include(v);
                if (result == .object or result == .dictionary) break;
            }
            return result;
        }
    };

    // In native-syntax mode an explicit undefined widens numeric
    // elements to the holey double profile. Its tagged payload remains
    // distinct from both V.empty and a numeric NaN.
    pub fn observeElement(self: *Object, value: V) void {
        const flags = &self.array_flags;
        flags.profile = flags.profile.include(value);
        if (value.is(V.empty) or (value.is(V.undef) and flags.profile == .double)) flags.had_holes = true;
    }

    pub fn observeLiteral(self: *Object, values: []const V) void {
        self.array_flags.profile = self.array_flags.profile.observe(values);
        for (values) |v| {
            if (v.is(V.empty) or (v.is(V.undef) and self.array_flags.profile == .double)) {
                self.array_flags.had_holes = true;
                break;
            }
        }
    }

    pub fn observeCapacity(self: *Object) void {
        self.array_flags.initial_dense = self.indexedLength() <= (1 << 25);
    }

    pub fn inheritElements(self: *Object, source: *const Object) void {
        const kind = source.elementProfile();
        if (kind != .dictionary and @backingInt(kind) > @backingInt(self.array_flags.profile)) self.array_flags.profile = kind;
        if (source.array_flags.had_holes or source.itemSlice().len < source.indexedLength()) self.array_flags.had_holes = true;
    }

    pub fn elementProfile(self: *const Object) ElementProfile {
        std.debug.assert(self.data == .array);
        return self.array_flags.profile.observe(self.itemSlice());
    }

    /// Zig does not expose tagged union payload offsets via @offsetOf.
    /// Query an actual tagged object in the compiler process.
    pub fn payloadOffset(comptime kind: DataKind) u32 {
        var o = Object{ .proto = V.nil, .data = @unionInit(Storage, @tagName(kind), undefined) };
        return @intCast(@intFromPtr(&@field(o.data, @tagName(kind))) - @intFromPtr(&o));
    }

    // Native code must establish the storage kind before using these
    // offsets. Private state follows all the inline fields.
    pub const internal_items_offset = @offsetOf(Internal, "vector") - @offsetOf(Internal, "base") - @offsetOf(Wide, "object");
    pub const items_offset = @offsetOf(Indexed, "vector") - @offsetOf(Indexed, "object");
    /// The embedded elements of a short array.
    pub const local_offset = local: {
        std.debug.assert(@offsetOf(ShortArray, "base") == 0 and @offsetOf(Indexed, "object") == 0);
        break :local @offsetOf(ShortArray, "local");
    };

    // Use the enclosing allocation to span the payload and the
    // adjacent tail. Never index a two-element array beyond its bound.
    pub inline fn inlineSlots(self: *Object) []V {
        std.debug.assert(self.data == .ordinary);
        if (self.header.storage == .pair) return @alignCast(&self.data.ordinary);
        std.debug.assert(self.header.storage == .record or self.header.storage == .normal);
        const wide: *Wide = @fieldParentPtr("object", self);
        const off = @offsetOf(Wide, "rest") - shapes.pair_count * @sizeOf(V);
        comptime {
            std.debug.assert(@offsetOf(Wide, "object") == 0);
            std.debug.assert(@offsetOf(Wide, "rest") == @sizeOf(Object));
            std.debug.assert(off + shapes.record_capacity * @sizeOf(V) == @sizeOf(Wide));
        }
        const bytes = std.mem.asBytes(wide);
        const slots: *[shapes.record_capacity]V = @ptrCast(@alignCast(bytes[off..][0 .. shapes.record_capacity * @sizeOf(V)]));
        std.debug.assert(@intFromPtr(slots) == @intFromPtr(&self.data.ordinary));
        return slots;
    }

    pub inline fn isRecord(self: *const Object) bool {
        return self.header.storage == .record or self.header.storage == .pair;
    }

    fn internal(self: *Object) *Internal {
        std.debug.assert(self.data == .ordinary and self.header.storage == .normal);
        const wide: *Wide = @fieldParentPtr("object", self);
        return @fieldParentPtr("base", wide);
    }

    pub fn localSlots(self: *Object) *[shapes.inline_count]V {
        std.debug.assert(self.header.storage == .small_array);
        const array: *ShortArray = @fieldParentPtr("base", self.indexed());
        return &array.local;
    }
    fn indexed(self: *Object) *Indexed {
        std.debug.assert(!self.isRecord() and self.data != .ordinary);
        return @fieldParentPtr("object", self);
    }

    pub fn allocationSize(self: *const Object) usize {
        return switch (self.header.storage) {
            .record => @sizeOf(Wide),
            .pair => @sizeOf(Pair),
            .large_array => @sizeOf(Indexed),
            .small_array => @sizeOf(ShortArray),
            .function => @sizeOf(FunctionRecord),
            .record_keys => @sizeOf(IteratorRecord),
            .normal => switch (self.data) {
                .bound => @sizeOf(BoundRecord),
                .iterator => @sizeOf(IteratorRecord),
                .ordinary => @sizeOf(Internal),
                .native => @sizeOf(NativeRecord),
                .function => unreachable,
                else => if (auxiliary(self.data)) @sizeOf(Auxiliary) else if (extended(self.data)) @sizeOf(Extended) else @sizeOf(Indexed),
            },
            .interned => unreachable,
        };
    }

    /// Dense array elements or private state such as bound arguments, class
    /// fields and collection entries. A missing element is V.empty.
    /// Ordinary record literals store even numeric keys in named properties.
    pub inline fn itemSlice(self: *const Object) []V {
        if (self.data == .ordinary) {
            if (self.header.storage != .normal) return &.{};
            return @constCast(self).internal().vector.items;
        }
        const record: *const Indexed = @fieldParentPtr("object", self);
        return record.vector.items;
    }
    /// Only arrays and objects allocated with private slots can resize this list.
    pub inline fn itemList(self: *Object) *List {
        if (self.data == .ordinary) return &self.internal().vector;
        return &self.indexed().vector;
    }

    // Native code must test the immutable storage byte before reading
    // any of these offsets. Other objects use the same bytes for JS data.
    pub const storage_offset = @offsetOf(Object, "header") + @offsetOf(Header, "storage");
    pub const function_tag = @backingInt(Header.Storage.function);

    pub fn codeOffset() u32 {
        return payloadOffset(.function) + @offsetOf(FunctionData, "code");
    }
    pub fn capturesOffset() u32 {
        return @offsetOf(FunctionRecord, "context") + @offsetOf(ClosureContext, "captures") - @offsetOf(FunctionRecord, "base") - @offsetOf(Indexed, "object");
    }
    pub fn contextOffset() u32 {
        return payloadOffset(.function) + @offsetOf(FunctionData, "context");
    }
    /// Only for a known JS function, which always has indexed storage.
    pub inline fn hasPrivateSlots(self: *const Object) bool {
        std.debug.assert(self.header.storage == .function);
        return @constCast(self).indexed().vector.items.len != 0;
    }
    pub inline fn functionCode(self: *const Object) ?*bc.Code {
        if (self.header.storage != .function) return null;
        return self.data.function.code;
    }
    pub const values_offset = @offsetOf(Object, "props") + @offsetOf(Properties, "storage");
    pub fn from(v: V) *Object {
        std.debug.assert(v.isObject());
        return v.ptr(Object);
    }
    pub fn valueOf(self: *const Object) V {
        return V.ref(.object, self);
    }

    pub fn resetProperties(self: *Object, heap: *Heap) void {
        self.props.deinit(heap.payloadAllocator());
        self.props = .{};
        self.shape = if (self.data == .array) shapes.array else shapes.dictionary;
    }

    pub fn refreshView(self: *Object) void {
        const view = self.data.view;
        const kind = bc.Indexed.from(view.kind) orelse return;
        const buf = view.backing();
        if (view.fixed != null and !buf.shared and !buf.resizable and !buf.detached) {
            view.direct_buffer = buf;
            view.direct_len = @min(view.length(), std.math.maxInt(u32));
            self.flags.direct_kind = @intCast(@backingInt(kind));
        }
    }

    // Some stores (including native helpers) have the receiver and the
    // embedding allocator, without a VM. Always use its owning heap for
    // property and element storage, including after a realm change.
    fn storageAllocator(self: *Object, fallback: Allocator) Allocator {
        // An inline record can acquire backing storage or descriptors.
        // Withdraw its page's bulk release before either can be installed.
        self.leaveBatch();
        if (self.realm) |r| if (r.budget) |b| return b.allocator();
        return fallback;
    }

    inline fn batchPage(self: *Object) *Heap.FreshRecords {
        std.debug.assert(self.isRecord() and self.array_flags.fresh_batch);
        return if (self.header.storage == .pair)
            Heap.Pairs.metadata(@fieldParentPtr("object", self))
        else
            Heap.Records.metadata(@fieldParentPtr("object", self));
    }

    inline fn leaveBatch(self: *Object) void {
        if (!self.array_flags.fresh_batch) return;
        self.batchPage().count = 0;
        self.array_flags.fresh_batch = false;
    }

    fn trackable(self: *Object) bool {
        if (self.realm == null or self.realm.?.bindings().is(self.valueOf()) or self.realm.?.global.is(self.valueOf())) return false;
        // Property and prototype barriers cover both compact and
        // dictionary objects. A function's captures are immutable cell
        // references. Home objects and class fields have their own barriers.
        return switch (self.data) {
            // Strong collections have barriers in ordered_table and
            // jit_output. Weak entries still need the ephemeron pass.
            .array, .boxed, .view, .date, .bound, .function, .map, .set => true,
            .native, .ordinary => self.itemSlice().len == 0,
            else => false,
        };
    }

    pub fn setHome(self: *Object, home: V) void {
        self.remember();
        self.data.function.context.home = home;
    }

    pub fn addField(self: *Object, parent: Allocator, key: V, value: V, flags: bc.Index) !void {
        const a = self.storageAllocator(parent);
        self.remember();
        try self.itemList().appendSlice(a, &.{ key, value, V.int(flags) });
    }

    inline fn resetRevision(self: *Object) void {
        if (self.array_flags.watched) {
            @import("jit_watch.zig").invalidate(self.realm.?, self.header.revision);
            self.array_flags.watched = false;
        }
        self.header.revision = 0;
    }

    fn installCallable(self: *Object, record: anytype, length: V, name: V, names: []const Name, writable: bool) void {
        std.debug.assert(self.props.layout == null and self.props.storage.dict == null);
        std.debug.assert(names.len >= 2 and names.len <= 5);
        record.fields[0] = length;
        record.fields[1] = name;
        var attributes: [5]Descriptor.Attributes = @splat(.{});
        attributes[0].configurable = true;
        attributes[1].configurable = true;
        attributes[names.len - 1].writable = writable;
        record.initial = .{ .function = .{ .names = names.ptr, .fields = &record.fields, .attributes = attributes, .count = @intCast(names.len) } };
        self.props = .{ .storage = .{ .dict = &record.initial } };
    }

    /// Give a new object several descriptors in one allocation. The names
    /// must live as long as the engine. The caller fills every field before
    /// the next allocation. Structural edits move to a dictionary.
    pub fn initRecord(self: *Object, parent: Allocator, names: []const Name) ![]Descriptor {
        std.debug.assert(self.props.count() == 0 and self.data != .array);
        const a = self.storageAllocator(parent);
        const store, const fields = try Properties.allocateFields(a, names.len);
        store.* = .{ .record = .{ .names = names, .fields = fields.ptr } };
        self.props.deinit(a);
        self.props = .{ .storage = .{ .dict = store } };
        self.shape = shapes.dictionary;
        return fields;
    }

    /// The unmapped element of an arguments object that still has its
    /// original properties. Element i has the i-th name.
    pub fn argument(self: *const Object, i: usize) ?V {
        if (self.data != .arguments or self.itemSlice().len != 0 or self.props.layout != null) return null;
        const store = self.props.storage.dict orelse return null;
        if (store.* != .record or i + 3 >= store.record.names.len) return null;
        const d = &store.record.fields[i];
        return if (d.accessor) null else d.value;
    }

    /// A prototype can outlive the function that created it. Its
    /// constructor property is independently writable and configurable.
    /// Most prototypes never acquire another property.
    pub fn initConstructor(self: *Object, parent: Allocator, function: V) !void {
        const a = self.storageAllocator(parent);
        std.debug.assert(self.data == .ordinary and self.props.count() == 0);
        const single = try a.create(Properties.Single);
        single.* = .{ .names = &.{"constructor"}, .desc = .builtin(function) };
        self.props = .{ .storage = .{ .dict = single.install(true) } };
        self.shape = shapes.dictionary;
    }

    pub fn initBoundProperties(self: *Object, label: Descriptor, length: f64) void {
        std.debug.assert(self.data == .bound);
        const record: *BoundRecord = @fieldParentPtr("base", self.indexed());
        self.installCallable(record, V.num(length), label.value, &.{ "length", "name" }, false);
        record.initial.function.bound_prefixes = label.metadata.bound_prefixes;
    }

    pub fn initNativeProperties(self: *Object, name: V, length: u32) void {
        std.debug.assert(self.data == .native);
        const record: *NativeRecord = @fieldParentPtr("base", self.indexed());
        self.installCallable(record, V.int(length), name, &.{ "length", "name" }, false);
    }

    /// Install the ECMAScript function keys in observable insertion order.
    /// This is called once, before publishing the closure to JavaScript.
    pub fn initFunctionProperties(self: *Object, name: V, proto: V, own_legacy: bool) void {
        const code = self.data.function.code;
        const record = FunctionRecord.from(self);
        const legacy = own_legacy and !code.strict and code.kind == .function and !code.generator and !code.async_fn;
        const names: []const Name = if (legacy) &.{ "length", "name", "arguments", "caller", "prototype" } else if (proto.is(V.undef)) &.{ "length", "name" } else &.{ "length", "name", "prototype" };
        std.debug.assert(!legacy or !proto.is(V.undef));
        const constructor = !proto.is(V.undef);
        record.fields[2] = proto;
        self.installCallable(record, V.int(code.length), name, names, constructor and (code.kind == .function or code.generator));
    }

    pub inline fn deferredArray(self: *const Object) bool {
        if (self.props.layout != null) return false;
        const store = self.props.storage.dict orelse return false;
        return store.* == .array_field;
    }

    /// Acquire an ordinary layout before reading a field or changing the
    /// property store. An allocation failure leaves the shared description
    /// and every live field intact for a retry.
    pub inline fn materializeFields(self: *Object, vm: *@import("vm.zig").Engine) error{OutOfMemory}!void {
        if (self.deferredArray()) try self.finishArray(vm);
    }

    noinline fn finishArray(self: *Object, vm: *@import("vm.zig").Engine) error{OutOfMemory}!void {
        const field = &self.props.storage.dict.?.array_field;
        const code = field.code.?;
        const ins = code.insts[field.pc];
        std.debug.assert(self.isRecord() and self.inlineSlots()[field.index].is(V.empty));
        const previous = vm.enterRealm(self.realm.?);
        defer _ = vm.enterRealm(previous);
        const values = code.constants[ins.b..][0..ins.c];
        const array = try vm.heap.literalArray(vm.proto(.array), values, 0, code.owner, ins.feedback == .number);
        self.remember();
        self.resetRevision();
        self.inlineSlots()[field.index] = array;
        const layout = field.layout.observeInline(self.inlineSlots()[0..field.layout.names.len], 0);
        self.props = .{ .layout = layout, .storage = .{ .slots = self.inlineSlots().ptr } };
        self.shape = layout.id;
        field.accessed = true;
    }

    pub fn replacePrototype(self: *Object, proto: V) void {
        @import("protectors.zig").prototype(self, proto);
        self.remember();
        // A primitive IC can guard both intrinsic prototypes by revision
        // only while the link between them is unchanged.
        self.resetRevision();
        self.proto = proto;
    }

    fn enqueue(self: *Object) void {
        self.realm.?.remembered.record(self);
    }

    /// Infallible barrier. After the first write, both interpreter
    /// and generated stores can update this object until the next GC.
    pub inline fn remember(self: *Object) void {
        if (!self.flags.clean) return;
        self.flags.clean = false;
        self.enqueue();
    }

    /// Reuse the original layout's key lookup when only property flags
    /// change. Withdraw the direct slot shape and revision before any
    /// code can observe a change of permissions or storage address.
    pub fn describeFields(self: *Object, parent: Allocator) !?[]Descriptor {
        const a = self.storageAllocator(parent);
        if (self.data != .ordinary) return null;
        if (self.realm) |r| if (r.bindings().is(self.valueOf()) or r.global.is(self.valueOf())) return null;
        if (self.props.descriptions()) |fields| {
            self.remember();
            self.resetRevision();
            return fields;
        }
        const layout = self.props.layout orelse return null;
        if (layout.names.len == 0 or layout.external) return null;
        const store, const fields = try Properties.allocateFields(a, layout.names.len);
        for (fields, 0..) |*desc, i| desc.* = .{ .value = self.props.storage.slots[i] };
        store.* = .{ .described = .{ .keys = layout, .fields = fields } };
        self.remember();
        self.resetRevision();
        self.props.deinit(a);
        self.props = .{ .storage = .{ .dict = store } };
        self.shape = shapes.dictionary;
        return fields;
    }

    pub fn sealCompact(self: *Object, freeze: bool) bool {
        const record = self.props.compactRecord() orelse return false;
        self.resetRevision();
        for (record.items(.key), record.items(.descriptor)) |name, *d| {
            if (@import("objects.zig").private(name)) continue;
            d.configurable = false;
            if (freeze and !d.accessor) d.writable = false;
        }
        return true;
    }

    pub fn dictionaryStorage(self: *Object, parent: Allocator) !*Properties.Dictionary {
        std.debug.assert(!self.deferredArray());
        const a = self.storageAllocator(parent);
        self.remember();
        self.resetRevision();
        // A global descriptor may be moved, deleted, frozen or changed
        // to an accessor through the dictionary returned to the caller.
        if (self.realm) |realm| if (realm.bindings().is(self.valueOf())) {
            realm.advanceGlobals();
        };
        const dict = try self.props.dictionaryStorage(a);
        if (self.shape != shapes.array) self.shape = shapes.dictionary;
        return dict;
    }

    /// A numeric transition only changes feedback, never key order, slot
    /// addresses or permissions. Keep described storage off the direct
    /// slot path even if it shares the same set of keys.
    pub fn adoptLayout(self: *Object, layout: *shapes.Layout) void {
        std.debug.assert(self.data == .ordinary);
        if (self.props.layout != null) {
            self.props.layout = layout;
            self.shape = layout.id;
        } else self.props.storage.dict.?.described.keys = layout;
    }

    pub fn observeField(self: *Object, index: usize, value: V) void {
        if (self.data != .ordinary) return;
        const layout = self.props.sharedKeys() orelse return;
        const next = layout.observe(index, value);
        next.markStore(index);
        if (next != layout) self.adoptLayout(next);
    }

    /// Append a data field after the caller proves the transition is
    /// legal, including agreement with inherited property descriptors.
    pub inline fn transition(self: *Object, parent: Allocator, next: *shapes.Layout, value: V) !void {
        const previous = self.props.layout.?;
        const i = previous.names.len;
        // No allocation, barrier queue, or invalidation is needed when
        // the next slot is in the object and the receiver is already dirty.
        if (self.data == .ordinary and i < previous.inline_capacity and !previous.external and
            !self.array_flags.fresh_batch and !self.flags.clean and !self.array_flags.watched)
        {
            @branchHint(.likely);
            const selected = next.appendInline(previous, value);
            self.header.revision = 0;
            self.props.storage.slots[i] = value;
            self.props.layout = selected;
            self.shape = selected.id;
            return;
        }
        return self.transitionSlow(parent, next, value);
    }

    noinline fn transitionSlow(self: *Object, parent: Allocator, next: *shapes.Layout, value: V) !void {
        const a = self.storageAllocator(parent);
        self.remember();
        self.resetRevision();
        const selected = if (self.data == .ordinary) next.append(self.props.layout.?, value) else next;
        try self.props.addSlot(a, selected, value);
        if (self.shape != shapes.array) self.shape = selected.id;
    }

    pub fn put(self: *Object, parent: Allocator, name: Name, desc: Descriptor) !void {
        std.debug.assert(!self.deferredArray());
        const a = self.storageAllocator(parent);
        @import("protectors.zig").property(self, name);
        self.remember();
        if (name.len > 0 and std.ascii.isDigit(name[0])) self.array_flags.sparse_indices = true;
        if (self.props.layout) |layout| {
            if (!desc.accessor and desc.writable and desc.enumerable and desc.configurable and
                desc.symbol.is(V.undef) and (name.len == 0 or name[0] < 0xfe))
            {
                if (layout.find(name)) |i| {
                    self.observeField(i, desc.value);
                    self.props.storage.slots[i] = desc.value;
                    return;
                }
                if (layout.next(name)) |next| {
                    try self.transition(a, next, desc.value);
                    return;
                }
            }
        }
        if (self.props.layout == null) if (self.props.storage.dict) |store| {
            if (store.* == .function) if (store.getIndex(name)) |i| {
                var edited = desc;
                edited.metadata.changed = true;
                if (store.function.replace(i, edited)) {
                    self.resetRevision();
                    return;
                }
            };
            if (store.* == .compact or store.* == .single) if (store.getPtr(name)) |slot| {
                self.resetRevision();
                slot.* = desc;
                slot.metadata.changed = true;
                return;
            };
        };
        if (!desc.accessor and desc.symbol.is(V.undef) and self.data == .ordinary) {
            if (self.props.sharedKeys()) |keys| if (keys.find(name)) |index| {
                if (try self.describeFields(a)) |fields| {
                    self.observeField(index, desc.value);
                    fields[index] = desc;
                    return;
                }
            };
        }
        if ((desc.accessor or !desc.symbol.is(V.undef) or self.props.compactRecord() != null) and
            self.props.fast() and self.props.count() < Properties.small_limit and !self.props.contains(name))
        {
            if (self.realm) |realm| {
                if (realm.protectors != null and !realm.global.is(self.valueOf()) and !realm.bindings().is(self.valueOf())) {
                    self.resetRevision();
                    try self.props.appendDescriptor(a, name, desc);
                    if (self.shape != shapes.array) self.shape = shapes.dictionary;
                    return;
                }
            }
        }
        const dict = try self.dictionaryStorage(a);
        if (dict.getPtr(name)) |d| {
            if (self.realm) |realm| {
                if (realm.binding_watches != null and realm.bindings().is(self.valueOf()) and
                    (desc.accessor or !desc.value.is(d.value))) @import("jit_global.zig").replaced(realm, name, false);
            }
            d.* = desc;
            d.metadata.changed = true;
            return;
        }
        const key = try a.dupe(u8, name);
        errdefer a.free(key);
        try dict.putNoClobber(a, key, desc);
    }

    pub fn remove(self: *Object, parent: Allocator, name: Name) !void {
        const a = self.storageAllocator(parent);
        const i = self.props.getIndex(name) orelse return;
        const dict = try self.dictionaryStorage(a);
        if (self.realm) |realm| {
            if (realm.binding_watches != null and realm.bindings().is(self.valueOf())) @import("jit_global.zig").replaced(realm, name, false);
        }
        a.free(dict.keys()[i]);
        dict.orderedRemoveAt(i);
    }

    /// Install storage in a plain, empty record. The caller fills every
    /// slot without re-entering JS or reaching a collection point.
    fn installSlots(self: *Object, parent: Allocator, layout: *shapes.Layout, sparse: bool) ![]V {
        const a = self.storageAllocator(parent);
        std.debug.assert(self.shape == shapes.initial and !layout.external);
        const n = layout.names.len;
        const slots = if (shapes.inlineSlots(layout.id)) self.props.storage.slots else (try a.alloc(V, layout.capacity())).ptr;
        self.props.storage.slots = slots;
        self.props.layout = layout;
        self.shape = layout.id;
        self.array_flags.sparse_indices = sparse;
        return slots[0..n];
    }

    /// A developer query, never a sufficient guard for generated code.
    /// Indexed names can differ between two instances, and dictionaries
    /// lay out their values in a table independent of the keys it contains.
    pub fn sameLayout(self: *const Object, other: *const Object) bool {
        if (self == other) return true;
        if (!self.proto.is(other.proto) or self.realm != other.realm or self.flags.extensible != other.flags.extensible or
            std.meta.activeTag(self.data) != std.meta.activeTag(other.data)) return false;
        const layout = self.props.sharedKeys();
        const rhs = other.props.sharedKeys();
        if ((layout == null) != (rhs == null)) return false;
        switch (self.data) {
            .ordinary => {
                if (layout == null and !self.props.fast() and !other.props.fast() and
                    !self.hasAccessors() and !other.hasAccessors()) return true;
                if (layout != rhs and !self.array_flags.sparse_indices and !other.array_flags.sparse_indices) return false;
            },
            .array => {
                if (self.array_flags.sealed != other.array_flags.sealed or self.array_flags.frozen != other.array_flags.frozen or
                    self.array_flags.length_writable != other.array_flags.length_writable) return false;
            },
            .arguments => if ((self.itemSlice().len == 0) != (other.itemSlice().len == 0)) return false,
            .view => if (self.data.view.kind != other.data.view.kind or
                self.data.view.backing().resizable != other.data.view.backing().resizable) return false,
            .boxed => if (self.data.boxed.tag() != other.data.boxed.tag()) return false,
            else => {},
        }
        if (layout != null and layout == rhs and self.props.layout != null and other.props.layout != null) return true;

        var left = FieldCursor{ .owner = self };
        var right = FieldCursor{ .owner = other };
        while (left.next()) |i| {
            const j = right.next() orelse return false;
            if (!std.mem.eql(u8, self.props.keys()[i], other.props.keys()[j])) return false;
            const a = self.props.at(i);
            const b = other.props.at(j);
            if (a.accessor != b.accessor or a.writable != b.writable or
                a.enumerable != b.enumerable or a.configurable != b.configurable) return false;
            if (a.accessor and (!a.get.is(b.get) or !a.set.is(b.set))) return false;
        }
        if (right.next() != null) return false;
        // The internal count is independent of the mutable "length" property.
        if (self.data == .arguments) return (left.present < self.data.arguments) == (right.present < other.data.arguments);
        return left.sparse() == right.sparse();
    }

    fn hasAccessors(self: *const Object) bool {
        if (self.props.layout != null) return false;
        const store = self.props.storage.dict orelse return false;
        if (store.* == .function or store.* == .array_field) return false;
        for (store.values()) |d| if (d.accessor) return true;
        return false;
    }

    const FieldCursor = struct {
        owner: *const Object,
        position: usize = 0,
        present: u32 = 0,
        used: usize = 0,
        limit: usize = 0,

        fn sparse(cursor: FieldCursor) bool {
            return cursor.limit >= cursor.used + 1024;
        }

        fn next(cursor: *FieldCursor) ?usize {
            const obj = cursor.owner;
            const keys = obj.props.keys();
            while (cursor.position < keys.len) {
                const index = cursor.position;
                cursor.position += 1;
                if (obj.array_flags.sparse_indices) {
                    if (@import("objects.zig").arrayIndex(keys[index])) |element| {
                        const d = obj.props.at(index);
                        if (!d.accessor and d.enumerable and
                            ((d.writable and d.configurable) or (!obj.flags.extensible and !d.configurable)))
                        {
                            cursor.used += 1;
                            cursor.limit = @max(cursor.limit, @as(usize, element) + 1);
                            if (element < obj.indexedLength()) cursor.present += 1;
                            continue;
                        }
                    }
                }
                return index;
            }
            return null;
        }
    };

    pub fn copyFields(self: *Object, a: Allocator, src: *const Object) !void {
        const layout = src.props.sharedKeys().?;
        // The clone is an ordinary record, not an instance created by
        // the source constructor. Never inherit its numeric field guards.
        const plain = if (shapes.Family.profiled(layout.id)) layout.table.family(layout.id).base else layout;
        self.remember();
        self.resetRevision();
        const dest = try self.installSlots(a, plain, src.array_flags.sparse_indices);
        if (src.props.descriptions()) |fields| {
            for (dest, fields) |*value, d| value.* = d.value;
        } else @memcpy(dest, src.props.storage.slots[0..dest.len]);
    }

    /// This is only used on a new ordinary object with no existing fields.
    /// A cold site populates the shared layout via normal transitions. If
    /// the table is full, put() can fall back to dictionary properties.
    pub fn initLiteral(self: *Object, a: Allocator, site: *bc.Literal, values: []const V) !void {
        return self.initFields(a, site, values, .literal);
    }

    const FieldOrigin = enum { literal, constructor };

    // An inlined constructor must follow exactly the same transitions
    // as the sequence of ordinary writes to its fresh receiver.
    pub fn initFields(self: *Object, a: Allocator, site: *bc.Literal, values: []const V, comptime origin: FieldOrigin) !void {
        if (site.layout) |layout| {
            @memcpy(try self.installSlots(a, layout.observeRecord(values), site.sparse_indices), values);
            return;
        }
        if (self.props.layout) |layout| {
            if (origin == .literal and !site.sparse_indices and layout == &layout.table.root) {
                const start = layout.table.literalRoot(site.names.len);
                self.props.layout = start;
                self.shape = start.id;
            }
        }
        for (site.names, values) |name, value| try self.put(a, name, .{ .value = value });
        site.layout = self.props.layout;
    }

    fn fromProgram(self: *const Object) bool {
        return switch (self.elementStorage()) {
            .constants, .numeric_constants => true,
            else => false,
        };
    }

    /// Use the tail of short arrays for mutable elements. Longer
    /// constant literals can borrow read-only slots in their source unit.
    pub fn initElements(self: *Object, heap: *Heap, values: []const V, reserve: usize, owner: ?*bc.Program) !void {
        const n = @max(reserve, values.len);
        if (n <= shapes.inline_count) {
            self.itemList().* = .initBuffer(self.localSlots());
            self.itemList().appendSliceAssumeCapacity(values);
            self.data.array.elements = .embedded;
        } else if (owner != null and n == values.len) {
            self.data.array.owner = owner.?;
            self.itemList().* = .fromOwnedSlice(@constCast(values));
            self.data.array.elements = .constants;
            self.array_flags.store_barrier = true;
        } else {
            try self.itemList().ensureTotalCapacityPrecise(heap.payloadAllocator(), n);
            heap.external_since_gc +|= self.itemList().capacity * @sizeOf(V);
            self.itemList().appendSliceAssumeCapacity(values);
        }
        self.data.array.length = @intCast(values.len);
    }

    pub fn ensureItems(self: *Object, heap: *Heap, needed: usize) !void {
        const before = self.itemList().capacity;
        if (needed <= before) return;
        // A pre-sized array often stops growing at its declared length.
        // Cap the allocator's normal growth there only if this still
        // gives geometric growth. Scripts can advance length one slot
        // at a time just before each write.
        const capacity = List.growCapacity(needed);
        const target = if (self.data == .array and self.indexedLength() >= needed and self.indexedLength() - before > before / 8)
            @min(capacity, self.indexedLength())
        else
            capacity;
        try self.itemList().ensureTotalCapacityPrecise(heap.payloadAllocator(), target);
        heap.external_since_gc +|= (self.itemList().capacity - before) * @sizeOf(V);
    }

    /// Prepare one dense write. The caller has checked permissions and
    /// will only fill holes between the old end and this index. Keep
    /// clean set so every later write still executes its barrier. Bulk
    /// moves, layout changes and failed bookkeeping go through the
    /// regular owner barrier. Reserving space preserves all indices.
    pub inline fn writableIndex(self: *Object, heap: *Heap, index: u32, input: V) !void {
        const needed = index + 1;
        if (self.flags.clean and self.elementStorage() == .dynamic and self.itemSlice().len >= 8192 and
            !self.array_flags.intrinsic_prototype and !self.array_flags.watched)
        {
            try self.ensureItems(heap, needed);
            if (input.bits < @as(u64, @backingInt(val.Tag.string)) << 48) return;
            if (self.realm.?.remembered.recordIndex(self, index)) return;
        }
        return self.writableElements(heap, needed);
    }

    pub fn writableElements(self: *Object, heap: *Heap, needed: usize) !void {
        if (self.array_flags.intrinsic_prototype and needed > 0) self.realm.?.protectors.?.no_elements = false;
        // Adding the first element to a prototype can change every
        // inherited hole, even without a named property transition.
        if (self.array_flags.watched) self.resetRevision();
        self.remember();
        if (self.data != .array or self.data.array.elements == .dynamic) return self.ensureItems(heap, needed);
        if (self.data.array.elements == .numeric_inline) {
            self.data.array.elements = .embedded;
            self.array_flags.store_barrier = self.array_flags.frozen;
        }
        if (self.data.array.elements == .embedded and needed <= shapes.inline_count) return;
        const n = @max(needed, self.itemSlice().len);
        var copy: std.ArrayList(V) = .empty;
        try copy.ensureTotalCapacityPrecise(heap.payloadAllocator(), @max(8, n));
        heap.external_since_gc +|= copy.capacity * @sizeOf(V);
        copy.appendSliceAssumeCapacity(self.itemSlice());
        self.itemList().* = copy;
        self.data.array.elements = .dynamic;
        self.array_flags.store_barrier = self.array_flags.frozen;
    }

    /// Small gaps can use the contiguous buffer. Larger gaps use named
    /// slots so a single far-away store does not materialize every hole.
    /// Keep the interpreter and optimized insertion threshold identical.
    pub fn denseIndex(self: *const Object, index: u32) bool {
        if (self.array_flags.profile == .dictionary) return false;
        if (self.array_flags.initial_dense and index < self.indexedLength() and self.indexedLength() <= (1 << 25)) return true;
        const len = self.itemSlice().len;
        return index < len + 1024 or (index < self.indexedLength() and index <= len + 4096);
    }

    pub fn append(self: *Object, heap: *Heap, value: V) !void {
        try self.writableElements(heap, self.itemSlice().len + 1);
        self.itemList().appendAssumeCapacity(value);
        self.data.array.length = @max(self.indexedLength(), @as(u32, @intCast(self.itemSlice().len)));
    }

    pub fn collection(self: *Object) *Collection {
        return switch (self.data) {
            .map, .set, .weak_set, .weak_map => |table| table,
            else => unreachable,
        };
    }

    fn deinit(self: *Object, heap: *Heap) void {
        const a = heap.payloadAllocator();
        self.props.deinit(a);
        if (!self.isRecord() and self.elementStorage() == .dynamic) self.itemList().deinit(a);
        switch (self.data) {
            .wasm_module => |m| m.deinit(),
            .wasm_instance => |s| s.deinit(),
            .wasm_continuation => |c| c.deinit(heap),
            .wasm_tag => |t| t.deinit(a),
            .wasm_aggregate => |o| a.free(o.fields),
            .wasm_exception => |e| a.free(e.values),
            .function => |f| if (f.context.captures.len != 0 and f.context.captures.ptr != @as([*]V, &FunctionRecord.from(self).local)) a.free(f.context.captures),
            .temporal => |record| a.destroy(record),
            .buffer => |buffer| {
                if (buffer.block) |shared| {
                    heap.releaseShared(shared);
                    shared.release();
                } else {
                    heap.resized(buffer.bytes.len, 0);
                    @import("byte_storage.zig").release(heap.a, buffer.bytes, buffer.mapped);
                }
            },
            .regexp => |re| if (re.owner) |owner| owner.release(),
            .map, .set, .weak_map, .weak_set => self.collection().deinit(a),
            .generator => |g| g.releaseFrame(a),
            else => {},
        }
    }
};

// Strip exactly the invariant low bits of the pool stride. In checked
// and fast builds the same type can have different sizes. Dividing by
// its largest power-of-two factor leaves an odd step, so adjacent pool
// slots visit every bucket before wrapping. Both JITs use this shift.
pub const key_shift: comptime_int = @ctz(@as(usize, @sizeOf(val.String)));

/// A runtime string can identify a compact field without keeping
/// the string alive. The layout ID proves the byte offset. Empty cache
/// entries must never match +0 on an object in dictionary mode.
pub const KeySlot = extern struct {
    key: u64 = 0,
    shape: u32 = std.math.maxInt(u32),
    offset: u32 = 0,

    pub const count = 256;
    // Keep the last two distinct key/layout pairs in each set. The
    // second way is a constant displacement from the first on both JITs.
    pub const sets = count / 2;
    pub const second = sets * @sizeOf(KeySlot);

    pub fn index(key: V) usize {
        return @intCast((key.bits >> key_shift) & (sets - 1));
    }

    pub fn address() u32 {
        comptime {
            std.debug.assert(@sizeOf(KeySlot) == 16 and @alignOf(val.String) >= 8);
        }
        return @offsetOf(@import("vm.zig").Engine, "heap") + @offsetOf(Heap, "key_slots");
    }
};

/// A dictionary can be reallocated, reordered or frozen without changing
/// its shape. Reuse an address only under a live, nonzero object revision.
/// Separate read and write permissions allow caching frozen data fields.
pub const DictionarySlot = extern struct {
    key: u64 = 0,
    address: usize = 0,
    read: u32 = 0,
    write: u32 = 0,

    pub const count = 256;
    pub const watch_bit = @bitOffsetOf(@FieldType(Object, "array_flags"), "watched");

    pub fn base() u32 {
        comptime std.debug.assert(@sizeOf(DictionarySlot) == 24 and @alignOf(val.String) >= 8);
        return @offsetOf(@import("vm.zig").Engine, "heap") + @offsetOf(Heap, "dictionary_slots");
    }
};

pub const Heap = struct {
    pub fn identifyBuiltins(self: *Heap, start: usize) void {
        for (self.members[start..self.live]) |h| {
            if (h.kind != .object) continue;
            const obj: *Object = @alignCast(@fieldParentPtr("header", h));
            if (obj.data != .native) continue;
            self.builtin_count += 1;
            obj.data.native.builtin_id = self.builtin_count;
        }
    }

    pub const empty_slot = 1536;

    builtin_count: u16 = 0,
    realm: ?*@import("vm.zig").Realm = null,
    a: Allocator,
    budget: ?*Budget = null,

    shared_blocks: std.AutoHashMapUnmanaged(*@import("shared.zig").Block, usize) = .empty,
    // A non-moving allocation index replaces the next pointer in each
    // header. Entries [0, old_count) are the old generation. Reserve an
    // index slot before taking storage from a pool, so publication and
    // reclamation cannot fail half way through a batch.
    members: []*Header = &.{},
    old_count: usize = 0,
    // When aging is enabled, first-time survivors stay in allocation
    // order between old_count and survivor_end. No per-object age byte.
    survivor_end: usize = 0,
    age_survivors: bool = false,
    batch_records: usize = 0,
    batch_nursery: bool = false,
    old_cells: ?*val.Cell = null,
    minor: bool = false,
    minor_collections: u64 = 0,
    minors_since_major: u8 = 0,
    major_limit: usize = 0,
    promotion_limit: usize = 0,
    external_in_minors: usize = 0,
    promoted: u64 = 0,
    rescanned: u64 = 0,
    pages: @import("pool.zig").Pages,
    objects: Records = .{},
    pairs: Pairs = .{},
    internal: Pool(Internal) = .{},
    indexed: Pool(Indexed) = .{},
    small_arrays: Pool(ShortArray) = .{},
    extended_objects: Pool(Extended) = .{},
    auxiliary_objects: Pool(Auxiliary) = .{},
    iterators: Pool(IteratorRecord) = .{},
    functions: Pool(FunctionRecord) = .{},
    bound_functions: Pool(BoundRecord) = .{},
    natives: Pool(NativeRecord) = .{},
    strings: Pool(val.String) = .{},
    // Weak, direct-mapped caches. The first 256 entries are characters,
    // then 1024 inline strings, 256 concatenations and the empty string.
    // All entries are cleared before any string storage is recycled.
    small_strings: [empty_slot + 1]?*val.String = @splat(null),
    // Only heap strings go here. A literal may belong to a separately
    // released program. Every collection invalidates all weak keys.
    key_slots: [KeySlot.count]KeySlot = @splat(.{}),
    dictionary_slots: [DictionarySlot.count]DictionarySlot = @splat(.{}),
    // Private, immutable arrays of own names, weak until an enumeration
    // takes a reference. Shape IDs and object revisions are heap-local.
    enumeration_keys: [32]struct { shape: u32 = shapes.dictionary, keys: V = V.undef } = @splat(.{}),
    enumeration_parent: u32 = 0,
    // The latest private for-in record, weak until the next collection.
    // Once exhausted no code can step it again, so a later loop in the
    // same realm can start over in the same storage.
    enumeration_record: ?*Object = null,
    cells: Pool(val.Cell) = .{},
    bigints: Pool(BigInt) = .{},
    last_revision: u32 = 0,
    // Non-owning indexes. Ephemeron convergence must visit weak tables,
    // not traverse the full old generation once per round of a minor GC.
    weak_tables: std.ArrayList(*Object) = .empty,
    weak_references: std.ArrayList(*Object) = .empty,
    shapes_table: ?*shapes.Table = null,
    gray: std.ArrayList(*Header) = .empty,
    code_gray: ?*bc.Program = null,
    symbols: std.StringHashMapUnmanaged(V) = .empty,
    live: usize = 0,
    threshold: usize = min_nursery,
    target_interval: usize = 0,
    external_since_gc: usize = 0,
    byte_threshold: usize = min_nursery * bytes_per_entry,
    collections: u64 = 0,
    freed: u64 = 0,
    /// Elements of old owners that the current or last minor read again.
    /// Fields read by native allocation keep their offsets above.
    rescanned_items: usize = 0,

    pub fn setBudget(self: *Heap, b: *Budget) void {
        std.debug.assert(self.live == 0);
        self.budget = b;
        self.byte_threshold = max_external;
        inline for (.{ "objects", "pairs", "internal", "indexed", "small_arrays", "auxiliary_objects", "extended_objects", "iterators", "functions", "bound_functions", "natives", "strings", "cells", "bigints" }) |name| {
            @field(self, name).budget = b;
        }
    }

    pub fn payloadAllocator(self: *const Heap) Allocator {
        return if (self.budget) |b| b.allocator() else self.a;
    }

    /// For source, code and the tables that describe them.
    pub fn programAllocator(self: *const Heap) Allocator {
        return if (self.budget) |b| b.programAllocator() else self.a;
    }

    /// For storage that dies with the current operation or compilation.
    pub fn workingAllocator(self: *const Heap) Allocator {
        return if (self.budget) |b| b.workingAllocator() else self.a;
    }

    pub fn pressure(self: *const Heap) bool {
        const b = self.budget orelse return false;
        return b.used >= b.next_gc or b.crowded();
    }

    // Shared buffers retain the whole reserved block, including through
    // aliases in another engine. Private buffers own just their byte slice.
    pub fn checkGrowth(self: *Heap, bytes: usize) !void {
        if (self.budget) |b| try b.check(bytes);
    }

    pub fn resized(self: *Heap, before: usize, after: usize) void {
        if (self.budget) |b| {
            std.debug.assert(before <= b.used and after -| before <= b.limit - b.used);
            b.used = b.used - before + after;
            b.unpaid +|= after -| before;
        }
        self.external_since_gc +|= after -| before;
    }

    pub fn retainShared(self: *Heap, block: *@import("shared.zig").Block) !void {
        const b = self.budget orelse return;
        if (self.shared_blocks.getPtr(block)) |refs| {
            refs.* += 1;
            return;
        }
        try b.charge(block.bytes.len);
        errdefer b.release(block.bytes.len);
        try self.shared_blocks.putNoClobber(self.a, block, 1);
    }

    fn releaseShared(self: *Heap, block: *@import("shared.zig").Block) void {
        const b = self.budget orelse return;
        const refs = self.shared_blocks.getPtr(block).?;
        refs.* -= 1;
        if (refs.* != 0) return;
        _ = self.shared_blocks.remove(block);
        b.release(block.bytes.len);
    }

    pub fn deinit(self: *Heap) void {
        while (self.live != 0) {
            const i = self.live - 1;
            self.prefetchSweep(0, i);
            self.live -= self.releaseDead(self.members[i], 0, i, false);
        }
        std.debug.assert(self.shared_blocks.count() == 0);
        self.shared_blocks.deinit(self.a);
        self.a.free(self.members);
        self.objects.deinit(&self.pages);
        self.pairs.deinit(&self.pages);
        self.internal.deinit(&self.pages);
        self.indexed.deinit(&self.pages);
        self.small_arrays.deinit(&self.pages);
        self.extended_objects.deinit(&self.pages);
        self.auxiliary_objects.deinit(&self.pages);
        self.iterators.deinit(&self.pages);
        self.functions.deinit(&self.pages);
        self.natives.deinit(&self.pages);
        self.bound_functions.deinit(&self.pages);
        self.strings.deinit(&self.pages);
        self.cells.deinit(&self.pages);
        self.bigints.deinit(&self.pages);
        self.pages.deinit();
        self.symbols.deinit(self.a);
        self.gray.deinit(self.a);
        self.weak_tables.deinit(self.a);
        self.weak_references.deinit(self.a);
        if (self.shapes_table) |table| table.deinit(self.payloadAllocator());
    }

    /// In tests, the number of times the runtime prepared an allocation.
    /// Records and arrays from machine code do not count.
    pub threadlocal var runtime_allocations: if (builtin.is_test) usize else u0 = 0;

    inline fn reserve(self: *Heap, n: usize) !void {
        if (builtin.is_test) runtime_allocations += n;
        if (n > self.members.len - self.live) try self.grow(n);
    }

    noinline fn grow(self: *Heap, n: usize) !void {
        var list: std.ArrayList(*Header) = .fromOwnedSlice(self.members);
        list.items.len = self.live;
        // The initial realm alone publishes over 1,700 headers.
        // Reserve one 16 KiB pointer block on 64-bit hosts so installing
        // the remaining intrinsics need not move that prefix.
        if (list.capacity == 0) {
            try list.ensureTotalCapacityPrecise(self.a, @max(2048, n));
        } else try list.ensureTotalCapacity(self.a, self.live +| n);
        self.members = list.allocatedSlice();
    }

    inline fn publish(self: *Heap, h: *Header) void {
        self.members[self.live] = h;
        self.live += 1;
    }

    /// A freshly concatenated name is likely to be used for a single
    /// insertion. Retaining all such names in the shared shape table can
    /// be much more expensive than an object-local dictionary. This is
    /// only a storage heuristic and never decides whether a key exists.
    pub fn newestString(self: *const Heap, name: Name) bool {
        if (self.live == 0) return false;
        const h = self.members[self.live - 1];
        if (h.kind != .string and h.kind != .substring) return false;
        const s: *const val.String = @alignCast(@fieldParentPtr("header", h));
        return s.data.ptr == name.ptr and s.data.len == name.len;
    }

    /// Ids are never recycled, including after a GC or an address reuse.
    /// After exhaustion new sites take the ordinary lookup path.
    pub fn revision(self: *Heap, obj: *Object) ?u32 {
        if (obj.header.revision == 0) {
            if (self.last_revision == std.math.maxInt(u32)) return null;
            self.last_revision += 1;
            obj.header.revision = self.last_revision;
        }
        return obj.header.revision;
    }

    /// Reserve inline slots only when initElements will use them.
    pub inline fn arrayStorage(self: *Heap, proto: V, count: usize) !V {
        return if (count > shapes.inline_count) self.plainObject(proto, .large_array) else self.plainObject(proto, .small_array);
    }

    pub inline fn literalArray(self: *Heap, proto: V, values: []const V, reserve_count: usize, owner: ?*bc.Program, numeric: bool) !V {
        const result = try self.arrayStorage(proto, @max(values.len, reserve_count));
        const array = Object.from(result);
        try array.initElements(self, values, reserve_count, owner);
        if (numeric and array.data.array.elements == .constants) array.data.array.elements = .numeric_constants;
        return result;
    }

    /// Instances and object literals store all keys in properties. Internal
    /// ordinary objects that also hold a list must use plain or object.
    pub inline fn plainRecord(self: *Heap, proto: V) !V {
        return self.plainObject(proto, .record);
    }

    pub inline fn plain(self: *Heap, proto: V, comptime kind: DataKind) !V {
        comptime std.debug.assert(kind == .ordinary or kind == .array);
        return self.plainObject(proto, if (kind == .array) .small_array else .normal);
    }

    inline fn plainObject(self: *Heap, proto: V, comptime storage: Header.Storage) !V {
        try self.reserve(1);
        const o = switch (storage) {
            .normal => &(try self.internal.create(&self.pages)).base.object,
            .small_array => &(try self.small_arrays.create(&self.pages)).base.object,
            .large_array => &(try self.indexed.create(&self.pages)).object,
            .record => &(try self.objects.create(&self.pages)).object,
            .function, .interned, .record_keys, .pair => unreachable,
        };
        const array = storage == .small_array or storage == .large_array;
        o.* = .{
            .header = .{ .kind = .object, .storage = storage },
            .proto = proto,
            .data = if (array) .{ .array = .{} } else .{ .ordinary = undefined },
            .realm = self.realm,
        };
        if (array) o.shape = shapes.array;
        if (storage == .normal or array) o.itemList().* = .empty;
        if (self.shapes_table) |table| {
            if (array) {
                o.props.layout = &table.array_root;
                o.props.storage = .{ .slots = @constCast(&[_]V{}) };
            } else {
                o.shape = shapes.initial;
                o.props.layout = &table.root;
                o.props.storage = .{ .slots = o.inlineSlots().ptr };
            }
        }
        self.publish(&o.header);
        return o.valueOf();
    }

    /// Construct a full-size record after the caller has checked the
    /// layout and all field types. Publish it only after copying the slots.
    pub inline fn fixedWideRecord(self: *Heap, proto: V, layout: *shapes.Layout, values: []const V, sparse: bool) !V {
        try self.reserve(1);
        const obj = &(try self.objects.create(&self.pages)).object;
        self.initWide(obj, proto, layout, values, sparse);
        self.publish(&obj.header);
        return obj.valueOf();
    }

    inline fn initWide(self: *Heap, obj: *Object, proto: V, layout: *shapes.Layout, values: []const V, sparse: bool) void {
        std.debug.assert(layout.inline_capacity == shapes.record_capacity and shapes.inlineSlots(layout.id));
        std.debug.assert(layout.names.len == values.len and values.len <= shapes.record_capacity);
        obj.* = .{
            .header = .{ .kind = .object, .storage = .record },
            .proto = proto,
            .data = .{ .ordinary = undefined },
            .realm = self.realm,
            .props = .{ .layout = layout },
            .shape = layout.id,
            .array_flags = .{ .sparse_indices = sparse },
        };
        const slots = obj.inlineSlots();
        obj.props.storage = .{ .slots = slots.ptr };
        @memcpy(slots[0..values.len], values);
    }

    /// Reserve and initialize a record inside a single-field wrapper.
    /// Both layouts have been validated. No allocation, safepoint or
    /// call into JavaScript can occur before both live slots are visible.
    pub inline fn wrappedRecords(self: *Heap, proto: V, layout: *shapes.Layout, values: []const V, sparse: bool, base: V, wrapper: *shapes.Layout, indexed: bool) ?V {
        if (self.members.len - self.live < 2) return null;
        const pair = self.objects.tryTwo() orelse return null;
        const inner = &pair[0].object;
        const outer = &pair[1].object;
        self.initWide(inner, proto, layout, values, sparse);
        self.initWide(outer, base, wrapper, &.{inner.valueOf()}, indexed);
        self.publish(&inner.header);
        self.publish(&outer.header);
        return outer.valueOf();
    }

    /// Both prototypes and the stable one-field layout are known.
    /// Probe both pools before changing either. Neither initialization
    /// can fail, transfer control or request a collection.
    pub inline fn wrappedEmpty(self: *Heap, array_proto: V, proto: V, layout: *shapes.Layout, sparse: bool) ?V {
        const table = self.shapes_table orelse return null;
        if (self.members.len - self.live < 2) return null;
        const storage = self.small_arrays.interior() orelse return null;
        const record = self.objects.interior() orelse return null;
        const child = &storage.take().base.object;
        const wrapper = &record.take().object;
        child.* = .{
            .header = .{ .kind = .object, .storage = .small_array },
            .realm = self.realm,
            .proto = array_proto,
            .shape = shapes.array,
            .data = .{ .array = .{ .elements = .embedded } },
            .props = .{ .layout = &table.array_root, .storage = .{ .slots = @constCast(&[_]V{}) } },
        };
        child.itemList().* = .initBuffer(child.localSlots());
        self.initWide(wrapper, proto, layout, &.{child.valueOf()}, sparse);
        self.publish(&child.header);
        self.publish(&wrapper.header);
        return wrapper.valueOf();
    }

    // Reserve all three objects before the first write. The probe in
    // small_arrays remains valid until take, even if the record pool
    // consumes a pair. Neither path grows the pool or charges a budget.
    pub inline fn nestedArray(self: *Heap, array_proto: V, proto: V, layout: *shapes.Layout, sparse: bool, base: V, parent: *shapes.Layout, indexed: bool, values: []V, index: usize) ?V {
        const table = self.shapes_table orelse return null;
        if (self.members.len - self.live < 3) return null;
        const storage = self.small_arrays.interior() orelse return null;
        const records = self.objects.tryTwo() orelse return null;
        const child = &storage.take().base.object;
        const wrapper = &records[0].object;
        const outer = &records[1].object;
        child.* = .{
            .header = .{ .kind = .object, .storage = .small_array },
            .realm = self.realm,
            .proto = array_proto,
            .shape = shapes.array,
            .data = .{ .array = .{ .elements = .embedded } },
            .props = .{ .layout = &table.array_root, .storage = .{ .slots = @constCast(&[_]V{}) } },
        };
        child.itemList().* = .initBuffer(child.localSlots());
        self.initWide(wrapper, proto, layout, &.{child.valueOf()}, sparse);
        values[index] = wrapper.valueOf();
        self.initWide(outer, base, parent, values, indexed);
        const n = self.live;
        self.members[n] = &child.header;
        self.members[n + 1] = &wrapper.header;
        self.members[n + 2] = &outer.header;
        self.live = n + 3;
        return outer.valueOf();
    }

    inline fn allocateRecord(self: *Heap, proto: V, cached: *const shapes.Layout) !*Object {
        std.debug.assert(shapes.inlineSlots(cached.id));
        try self.reserve(1);
        const small = cached.inline_capacity == shapes.pair_count;
        const o = if (small) &(try self.pairs.create(&self.pages)).object else &(try self.objects.create(&self.pages)).object;
        o.* = .{
            .header = .{ .kind = .object, .storage = if (small) .pair else .record },
            .proto = proto,
            .data = .{ .ordinary = undefined },
            .realm = self.realm,
        };
        return o;
    }

    // A deferred array keeps its recipe in the property store, leaving
    // the same in-object slots as the eventual materialized layout.
    pub inline fn deferredRecord(self: *Heap, proto: V, store: *Properties.Store, values: []const V) !V {
        const field = &store.array_field;
        const o = try self.allocateRecord(proto, field.layout);
        o.props.storage = .{ .dict = store };
        const slots = o.inlineSlots()[0..values.len];
        @memcpy(slots, values);
        slots[field.index] = V.empty;
        self.publish(&o.header);
        return o.valueOf();
    }

    /// Install a cached short layout and its inline slots as one record.
    /// Recheck field feedback on every instance. The site owns the key
    /// sequence and the table owns all versions of the same layout.
    pub inline fn createRecord(self: *Heap, proto: V, site: *bc.Literal, values: []const V, comptime origin: Object.FieldOrigin, numbers: u8) !V {
        if (site.layout) |cached| if (shapes.inlineSlots(cached.id)) {
            std.debug.assert(cached.names.len == values.len and values.len <= shapes.record_capacity);
            const o = try self.allocateRecord(proto, cached);
            const layout = cached.observeInline(values, numbers);
            o.props.layout = layout;
            o.shape = layout.id;
            o.array_flags.sparse_indices = site.sparse_indices;
            o.props.storage = .{ .slots = o.inlineSlots().ptr };
            inline for (0..shapes.record_capacity) |i| {
                if (i < values.len) o.inlineSlots()[i] = values[i];
            }
            self.publish(&o.header);
            site.layout = layout;
            return o.valueOf();
        };
        const instance = try self.plainRecord(proto);
        try Object.from(instance).initFields(self.a, site, values, origin);
        return instance;
    }

    /// Materialize a guarded numeric literal loop directly from its
    /// scratch columns. Each record is an ordinary independently traced
    /// object. The first column may double as the output slice for Maps.
    pub fn literalBatch(self: *Heap, proto: V, site: *bc.Literal, columns: []const V, stride: usize, out: []V) !void {
        const layout = site.layout.?;
        std.debug.assert(shapes.inlineSlots(layout.id) and site.names.len == layout.names.len);
        std.debug.assert(out.len <= stride and columns.len >= stride * layout.names.len);
        const width = layout.names.len;
        std.debug.assert(width > 0 and width <= shapes.inline_count);
        const record = Object{
            .header = .{ .kind = .object, .storage = .record },
            .proto = proto,
            .data = .{ .ordinary = undefined },
            .realm = self.realm,
            .props = .{ .layout = layout },
            .shape = layout.id,
            .array_flags = .{ .sparse_indices = site.sparse_indices, .fresh_batch = true },
        };
        if (layout.inline_capacity == shapes.pair_count)
            try self.fillRecords(.pair, &record, width, columns, stride, out)
        else
            try self.fillRecords(.record, &record, width, columns, stride, out);
        self.batch_records +|= out.len;
    }

    // Keep the template intact for a block copy, then specialize the
    // inner loop once per page. Read all columns before replacing column
    // zero with the reference when the output aliases the input.
    noinline fn fillRecords(self: *Heap, comptime storage: Header.Storage, record: *const Object, width: usize, columns: []const V, stride: usize, out: []V) !void {
        const pool = if (storage == .pair) &self.pairs else &self.objects;
        const capacity = if (storage == .pair) shapes.pair_count else shapes.inline_count;
        var index: usize = 0;
        try self.reserve(out.len);
        while (index < out.len) {
            const block = try pool.createBatch(&self.pages, out.len - index);
            if (block.len >= 8) @TypeOf(pool.*).metadata(&block[0]).append(self.collections, self.live + block.len, block.len);
            switch (width) {
                inline 1...capacity => |fields| {
                    const items = self.members[self.live..][0..block.len];
                    const dst = out[index..][0..block.len];
                    for (block, items, dst, 0..) |*rec, *slot, *result, j| {
                        const o = &rec.object;
                        o.* = record.*;
                        o.header.storage = storage;
                        const slots = o.inlineSlots();
                        o.props.storage = .{ .slots = slots.ptr };
                        inline for (0..fields) |k| slots[k] = columns[k * stride + index + j];
                        slot.* = &o.header;
                        result.* = o.valueOf();
                    }
                    index += block.len;
                },
                else => unreachable,
            }
            self.live += block.len;
        }
    }

    /// Adopt the caller's captures if present. For a newly compiled
    /// closure, reserve the requested number of cell references and fill
    /// them before the next safepoint. Neither path can move a live cell.
    pub fn function(self: *Heap, proto: V, closure: Closure, count: ?usize) !V {
        try self.reserve(1);
        const record = try self.functions.create(&self.pages);
        errdefer self.functions.destroy(&self.pages, record);
        record.base.vector = .empty;
        record.context = .{
            .lexical_this = closure.lexical_this,
            .lexical_target = closure.lexical_target,
            .super_owner = closure.super_owner,
            .home = closure.home,
        };
        var captures = closure.captures;
        if (count) |n| {
            std.debug.assert(closure.captures.len == 0);
            captures = if (n <= record.local.len) record.local[0..n] else try self.payloadAllocator().alloc(V, n);
        }
        record.context.captures = captures;
        record.base.object = .{
            .proto = proto,
            .data = .{ .function = .{ .code = closure.code, .context = &record.context } },
            .realm = self.realm,
            .header = .{ .kind = .object, .storage = .function },
        };
        self.publish(&record.base.object.header);
        return record.base.object.valueOf();
    }

    /// Native functions use a fixed record with the callable's own
    /// descriptors. Publish the bare object before allocating the name
    /// so allocation failure leaves a complete, collectible object.
    pub fn nativeFunction(self: *Heap, proto: V, payload: Native, length: ?u32) !V {
        try self.reserve(1);
        const record = try self.natives.create(&self.pages);
        record.base.vector = .empty;
        record.native = payload;
        record.base.object = .{ .proto = proto, .data = .{ .native = &record.native }, .realm = self.realm };
        self.publish(&record.base.object.header);
        if (length) |len| record.base.object.initNativeProperties(try self.string(payload.name, false), len);
        return record.base.object.valueOf();
    }

    pub fn boundFunction(self: *Heap, proto: V, target: V, receiver: V) !V {
        try self.reserve(1);
        const record = try self.bound_functions.create(&self.pages);
        record.base.vector = .empty;
        record.base.object = .{ .proto = proto, .data = .{ .bound = .{ .target = target, .receiver = receiver } }, .realm = self.realm };
        self.publish(&record.base.object.header);
        return record.base.object.valueOf();
    }

    // Iterators need a traced list for arbitrary prototype chains, but
    // their fixed state fits beside it without reserving a full Data union.
    pub inline fn iteratorRecord(self: *Heap, proto: V, iter: Iterator) !V {
        try self.reserve(1);
        const allocation = try self.iterators.create(&self.pages);
        allocation.iterator = iter;
        const o = &allocation.base.object;
        o.* = .{ .proto = proto, .data = .{ .iterator = &allocation.iterator }, .realm = self.realm };
        allocation.base.vector = .empty;
        self.publish(&o.header);
        return o.valueOf();
    }

    pub fn object(self: *Heap, proto: V, data: Data) !V {
        // Reserve first so a failed allocation cannot publish a partial
        // entry or leave an allocated object outside the allocation index.
        switch (data) {
            .weak_map, .weak_set => try self.weak_tables.ensureUnusedCapacity(self.a, 1),
            .weak_ref, .registry => try self.weak_references.ensureUnusedCapacity(self.a, 1),
            else => {},
        }
        const shared = if (data == .buffer) data.buffer.block else null;
        if (shared) |block| {
            try self.retainShared(block);
        } else if (data == .buffer) try self.checkGrowth(data.buffer.bytes.len +| @sizeOf(Extended));
        errdefer if (shared) |block| self.releaseShared(block);
        const o: *Object, const storage: Storage = switch (data) {
            .array => return self.plain(proto, .array),
            .ordinary => return self.plain(proto, .ordinary),
            .function => |f| return self.function(proto, f, null),
            .native => |payload| return self.nativeFunction(proto, payload, null),
            .bound => |payload| return self.boundFunction(proto, payload.target, payload.receiver),
            .iterator => |it| return self.iteratorRecord(proto, it),
            inline else => |payload, kind| blk: {
                try self.reserve(1);
                if (comptime auxiliary(kind)) {
                    const allocation = try self.auxiliary_objects.create(&self.pages);
                    allocation.extra = @unionInit(Extra, @tagName(kind), payload);
                    break :blk .{ &allocation.base.object, @unionInit(Storage, @tagName(kind), &@field(allocation.extra, @tagName(kind))) };
                }
                if (comptime extended(kind)) {
                    const allocation = try self.extended_objects.create(&self.pages);
                    allocation.extra = data;
                    break :blk .{ &allocation.base.object, @unionInit(Storage, @tagName(kind), &@field(allocation.extra, @tagName(kind))) };
                }
                break :blk .{ &(try self.indexed.create(&self.pages)).object, @unionInit(Storage, @tagName(kind), if (kind == .arguments) 0 else payload) };
            },
        };
        o.* = .{ .proto = proto, .data = storage, .realm = self.realm };
        o.indexed().vector = .empty;
        switch (data) {
            .weak_map, .weak_set => self.weak_tables.appendAssumeCapacity(o),
            .weak_ref, .registry => self.weak_references.appendAssumeCapacity(o),
            .function => unreachable,
            .regexp => o.props.storage = .{ .dict = o.data.regexp.initial.install(false) },
            .view => if (data.view.buffer.isObject()) o.refreshView(),
            else => {},
        }
        if ((data == .map or data == .set or data == .weak_map or data == .weak_set or data == .date) and self.shapes_table != null) {
            // The payload belongs to the collection or Date. Named fields
            // have ordinary descriptors and start in external storage.
            o.shape = shapes.out_of_line;
            o.props.layout = &self.shapes_table.?.external_root;
            o.props.storage = .{ .slots = @constCast(&[_]V{}) };
        }
        if (data == .buffer) {
            if (shared == null) self.resized(0, data.buffer.bytes.len) else self.external_since_gc +|= data.buffer.bytes.len;
        }
        self.publish(&o.header);
        return o.valueOf();
    }

    fn shortKey(bytes: Name) usize {
        // The native character paths depend on the first 256 slots being
        // dedicated to Latin-1 code units. Never alias invalid encodings.
        if (bytes.len == 0) return empty_slot;
        if (bytes.len == 1) return if (bytes[0] < 128) bytes[0] else 256 + @as(usize, bytes[0]);
        if (bytes.len == 2 and (bytes[0] == 0xc2 or bytes[0] == 0xc3) and bytes[1] & 0xc0 == 0x80)
            return (bytes[0] & 3) << 6 | (bytes[1] & 63);
        const word = if (bytes.len >= 4) std.mem.readInt(u32, bytes[0..4], .little) else @as(u32, bytes[0]) | (@as(u32, bytes[1]) << 8);
        const tail = if (bytes.len >= 4) std.mem.readInt(u32, bytes[bytes.len - 4 ..][0..4], .little) else @as(u32, bytes[bytes.len - 1]);
        const mixed = word ^ std.math.rotl(u32, tail, 13) ^ (@as(u32, @intCast(bytes.len)) << 24);
        return 256 + ((mixed *% 0x9e3779b1) >> 22);
    }

    // Decimal indices fit in the inline storage and use one byte per
    // code unit. Format at the end, then move to the normal string base.
    // A long sequence of distinct indices would evict other short strings.
    inline fn initIndex(s: *val.String, i: usize) void {
        s.* = .{ .header = .{ .kind = .string }, .storage = .{ .small = undefined }, .data = undefined };
        const buf = s.storage.small[0..20];
        const digits = @import("text.zig").indexBytes(buf, i);
        std.mem.copyForwards(u8, buf[0..digits.len], digits);
        s.data = buf[0..digits.len];
        s.length = digits.len;
    }

    pub fn decimalString(self: *Heap, i: usize) !V {
        try self.reserve(1);
        const s = try self.strings.create(&self.pages);
        initIndex(s, i);
        self.publish(&s.header);
        return V.ref(.string, s);
    }

    /// Complete a fresh, preallocated list in index order. Each batch
    /// publishes only initialized strings, including on an allocation
    /// failure partway through the list.
    pub fn appendIndexStrings(self: *Heap, list: *List, n: usize) !void {
        std.debug.assert(list.items.len <= n and n <= list.capacity);
        try self.reserve(n - list.items.len);
        while (list.items.len < n) {
            const block = try self.strings.createBatch(&self.pages, n - list.items.len);
            for (block, self.live.., list.items.len..) |*s, slot, i| {
                initIndex(s, i);
                self.members[slot] = &s.header;
                list.appendAssumeCapacity(V.ref(.string, s));
            }
            self.live += block.len;
        }
    }

    pub fn string(self: *Heap, bytes: Name, comptime symbol: bool) !V {
        if (!symbol and bytes.len <= val.String.inline_capacity) return self.shortString(bytes, null);
        return self.freshString(bytes, symbol);
    }

    fn shortString(self: *Heap, bytes: Name, units: ?usize) !V {
        const id = shortKey(bytes);
        const entry = &self.small_strings[id];
        if (entry.*) |hit| {
            // The character and empty buckets have exactly one encoding.
            // Other keys can collide. Compare both words used by shortKey
            // when they cover the input, including any overlapping bytes.
            if (id < 256 or id == empty_slot) return V.ref(.string, hit);
            if (hit.data.len == bytes.len) {
                const saved = hit.storage.small[0..bytes.len];
                const same = if (bytes.len >= 4 and bytes.len <= 8)
                    std.mem.eql(u8, bytes[0..4], saved[0..4]) and
                        std.mem.eql(u8, bytes[bytes.len - 4 ..][0..4], saved[bytes.len - 4 ..][0..4])
                else
                    std.mem.eql(u8, bytes, saved);
                if (same) return V.ref(.string, hit);
            }
        }
        return self.saveShort(entry, bytes, "", units);
    }

    // The storage belongs to the new string. Even when one of the inputs
    // is a literal, the result can outlive the program that owns it.
    inline fn saveShort(self: *Heap, entry: *?*val.String, a: Name, b: Name, units: ?usize) !V {
        try self.reserve(1);
        const s = try self.strings.create(&self.pages);
        s.* = .{ .header = .{ .kind = .string }, .storage = .{ .small = undefined }, .data = undefined };
        const data = s.storage.small[0 .. a.len + b.len];
        @memcpy(data[0..a.len], a);
        @memcpy(data[a.len..], b);
        s.data = data;
        s.length = units orelse @import("text.zig").len(data);
        self.publish(&s.header);
        entry.* = s;
        return V.ref(.string, s);
    }

    noinline fn freshString(self: *Heap, bytes: Name, comptime symbol: bool) !V {
        // Repeated medium-sized captures own their bytes. Keep a weak
        // candidate until the next collection and check the entire span.
        const bucket = if (!symbol and bytes.len < 128) blk: {
            const key = std.hash.Wyhash.hash(0, bytes);
            const entry = &self.small_strings[1280 + (key & 255)];
            if (entry.*) |hit| if (std.mem.eql(u8, bytes, hit.data)) return V.ref(.string, hit);
            break :blk entry;
        } else null;
        try self.reserve(1);
        const s = try self.strings.create(&self.pages);
        errdefer self.strings.destroy(&self.pages, s);
        const data = try s.allocate(self.payloadAllocator(), bytes.len, symbol);
        errdefer s.deinit(self.payloadAllocator());
        @memcpy(data, bytes);
        if (!s.isInline()) self.external_since_gc +|= bytes.len;
        if (symbol) try self.symbols.putNoClobber(self.a, s.data, V.ref(.symbol, s)) else try s.index(self.payloadAllocator());
        self.publish(&s.header);
        if (bucket) |entry| entry.* = s;
        return V.ref(if (symbol) .symbol else .string, s);
    }

    /// Immutable substring within a known string. Repeatedly taking the
    /// suffix of a document should take linear time in the input length.
    /// Copy small spans so a long-lived token cannot pin a large document.
    pub fn substring(self: *Heap, parent: *const val.String, start: usize, end: usize) !V {
        if (start >= end) return self.string("", false);
        if (start == 0 and end == parent.length) return V.ref(.string, parent);
        const begin = parent.offset(start);
        const bytes = parent.data[begin..parent.offset(end)];
        const root = viewRoot(parent, bytes.len) orelse return self.string(bytes, false);
        return self.createStringView(root, parent, bytes, start, end - start);
    }

    /// A regex match or tokenizer already has byte boundaries in the
    /// subject's CESU-8 representation. Compute unit offsets only for views.
    pub fn stringSpan(self: *Heap, subject: V, bytes: Name) !V {
        if (!subject.isString()) return self.string(bytes, false);
        const parent = subject.ptr(val.String);
        if (bytes.len == parent.data.len) return subject;
        const root = viewRoot(parent, bytes.len) orelse return self.string(bytes, false);
        const begin = @intFromPtr(bytes.ptr) - @intFromPtr(parent.data.ptr);
        const start = parent.unitsBefore(begin);
        const end = if (begin + bytes.len == parent.data.len) parent.length else parent.unitsBefore(begin + bytes.len);
        return self.createStringView(root, parent, bytes, start, end - start);
    }

    fn viewRoot(parent: *const val.String, size: usize) ?*const val.String {
        if (size < 64) return null;
        const root = if (parent.header.kind == .substring) parent.storage.view.root else parent;
        if (size < root.data.len / 8) return null;
        return root;
    }

    fn createStringView(self: *Heap, root: *const val.String, parent: *const val.String, bytes: Name, start: usize, length: usize) !V {
        try self.reserve(1);
        const s = try self.strings.create(&self.pages);
        const base = if (parent.header.kind == .substring) parent.storage.view.start else 0;
        const byte = @intFromPtr(bytes.ptr) - @intFromPtr(root.data.ptr);
        std.debug.assert(byte + bytes.len <= root.data.len and base + start + length <= root.length);
        s.* = .{
            .header = .{ .kind = .substring },
            .storage = .{ .view = .{ .root = root, .start = base + start, .byte = byte } },
            .data = bytes,
            .length = length,
        };
        self.publish(&s.header);
        return V.ref(.string, s);
    }

    /// Write a flat string directly into its final storage. The producer
    /// knows the encoded byte count and UTF-16 length. It cannot run JS
    /// or trigger GC before publication.
    pub fn fillString(self: *Heap, bytes: usize, units: usize, producer: anytype) !V {
        std.debug.assert(units <= bytes);
        try self.reserve(1);
        const s = try self.strings.create(&self.pages);
        errdefer self.strings.destroy(&self.pages, s);
        const data = try s.allocate(self.payloadAllocator(), bytes, false);
        errdefer s.deinit(self.payloadAllocator());
        producer.fill(data);
        try s.indexLength(self.payloadAllocator(), units);
        if (!s.isInline()) self.external_since_gc +|= bytes;
        self.publish(&s.header);
        return V.ref(.string, s);
    }

    /// The first append makes an uncached copy. Only the activation
    /// that created it can extend it, while the JIT proves no other
    /// code can observe a prefix. Long strings use the same amortized
    /// growth and UTF-16 index as ordinary concatenation.
    pub inline fn appendPrivate(self: *Heap, left: V, right: V, reuse: bool) !V {
        const s = left.ptr(val.String);
        const tail = right.ptr(val.String);
        const before = s.data.len;
        const n = before + tail.data.len;
        const units = s.length + tail.length;
        std.debug.assert(self.budget == null);
        const alloc = self.payloadAllocator();
        if (!reuse) {
            if (n >= 128) {
                std.debug.assert(before != 0 and tail.data.len != 0);
                return self.joinStrings(left, s.data, tail.data, units);
            }
            try self.reserve(1);
            const fresh = try self.strings.create(&self.pages);
            errdefer self.strings.destroy(&self.pages, fresh);
            const data = try fresh.allocate(alloc, n, false);
            @memcpy(data[0..before], s.data);
            @memcpy(data[before..], tail.data);
            fresh.length = units;
            if (!fresh.isInline()) self.external_since_gc +|= n;
            self.publish(&fresh.header);
            return V.ref(.string, fresh);
        }

        std.debug.assert(s != tail and s.header.kind == .string and s.header.revision == 0);
        if (n >= 128) {
            self.external_since_gc +|= try s.extend(alloc, tail.data, units);
            return left;
        }
        const data = try self.growPrivate(s, n);
        @memcpy(data[before..], tail.data);
        s.data = data;
        s.length = units;
        return left;
    }

    pub fn concatenate(self: *Heap, left: V, prefix: Name, suffix: Name) !V {
        return self.joinStrings(left, prefix, suffix, null);
    }

    /// A sequence of consecutive integers visits consecutive cache slots.
    /// Check both spans on a hit. Neither the operand order nor the full
    /// string is encoded in the slot number.
    pub fn joinInteger(self: *Heap, left: V, operand: *const val.String, i: i32, digits: Name) !V {
        const bytes = operand.data;
        const head = if (left.isString()) bytes else digits;
        const tail = if (left.isString()) digits else bytes;
        const units = operand.length + digits.len;
        const size = bytes.len + digits.len;
        if (size > val.String.inline_capacity or bytes.len == 0)
            return self.joinStrings(left, head, tail, units);
        const key = @as(u32, @bitCast(i)) +% (@as(u32, bytes[0]) * 75 + @as(u32, @intCast(bytes.len)) * 37);
        const entry = &self.small_strings[256 + (key & 1023)];
        if (entry.*) |hit| if (hit.data.len == size and std.mem.eql(u8, hit.data[0..head.len], head) and
            std.mem.eql(u8, hit.data[head.len..], tail)) return V.ref(.string, hit);
        return self.saveShort(entry, head, tail, units);
    }

    /// Two consecutive additions can produce one short flat string.
    /// Preserve the normal short-string cache and let long strings use
    /// append buffers so repeated growth stays amortized linear.
    pub fn joinThree(self: *Heap, a: *const val.String, b: *const val.String, c: *const val.String, private: bool) !?V {
        const size = a.data.len + b.data.len + c.data.len;
        if (size > 128) return null;
        if (!private and size <= val.String.inline_capacity) {
            var small: [val.String.inline_capacity]u8 = undefined;
            copyThree(small[0..size], a.data, b.data, c.data);
            return try self.shortString(small[0..size], a.length + b.length + c.length);
        }
        try self.reserve(1);
        const s = try self.strings.create(&self.pages);
        errdefer self.strings.destroy(&self.pages, s);
        const data = try s.allocate(self.payloadAllocator(), size, false);
        errdefer s.deinit(self.payloadAllocator());
        copyThree(data, a.data, b.data, c.data);
        if (!s.isInline()) self.external_since_gc +|= size;
        try s.indexLength(self.payloadAllocator(), a.length + b.length + c.length);
        self.publish(&s.header);
        return V.ref(.string, s);
    }

    // Only the active frame has a reference to this unpublished prefix.
    // At up to 128 bytes it is either ASCII or shorter than the threshold
    // for a UTF-16 index. On allocation failure the prefix stays intact.
    inline fn growPrivate(self: *Heap, s: *val.String, n: usize) ![]u8 {
        std.debug.assert(self.budget == null and n >= s.data.len and n <= 128);
        std.debug.assert(s.header.kind == .string and s.header.revision == 0);
        if (n <= val.String.inline_capacity) return s.storage.small[0..n];
        const alloc = self.payloadAllocator();
        if (s.isInline()) {
            const data = try alloc.alloc(u8, n);
            @memcpy(data[0..s.data.len], s.data);
            s.storage = .{ .large = .{} };
            self.external_since_gc +|= n;
            return data;
        }
        std.debug.assert(s.storage.large.source.buffer == null);
        const data = try alloc.realloc(@constCast(s.data), n);
        self.external_since_gc +|= n - s.data.len;
        return data;
    }

    pub fn extendThree(self: *Heap, s: *val.String, b: *const val.String, c: *const val.String) !?V {
        const before = s.data.len;
        const size = before + b.data.len + c.data.len;
        if (size > 128) return null;
        std.debug.assert(s != b and s != c);
        const data = try self.growPrivate(s, size);
        @memcpy(data[before..][0..b.data.len], b.data);
        @memcpy(data[before + b.data.len ..], c.data);
        s.data = data;
        s.length += b.length + c.length;
        return V.ref(.string, s);
    }

    inline fn copyThree(dest: []u8, a: Name, b: Name, c: Name) void {
        @memcpy(dest[0..a.len], a);
        @memcpy(dest[a.len..][0..b.len], b);
        @memcpy(dest[a.len + b.len ..], c);
    }

    /// Two JS strings already know their UTF-16 lengths. Native callers
    /// can also supply raw spans, in which case count the units here.
    pub fn joinStrings(self: *Heap, left: V, prefix: Name, suffix: Name, units: ?usize) !V {
        if (left.isString() and suffix.len == 0) return left;
        if (prefix.len + suffix.len <= val.String.inline_capacity) {
            var data: [val.String.inline_capacity]u8 = undefined;
            @memcpy(data[0..prefix.len], prefix);
            @memcpy(data[prefix.len..][0..suffix.len], suffix);
            return self.shortString(data[0 .. prefix.len + suffix.len], units);
        }
        const size = prefix.len + suffix.len;
        // Compare both spans before sharing an immutable result. No operand
        // address, possibly owned by an unloaded program, is retained.
        const bucket = if (size < 128) blk: {
            const key = (shortKey(prefix) *% 31 +% shortKey(suffix)) & 255;
            const entry = &self.small_strings[1280 + key];
            if (entry.*) |hit| if (hit.data.len == size and
                std.mem.eql(u8, hit.data[0..prefix.len], prefix) and
                std.mem.eql(u8, hit.data[prefix.len..], suffix)) return V.ref(.string, hit);
            break :blk entry;
        } else null;
        try self.reserve(1);
        const s = try self.strings.create(&self.pages);
        errdefer self.strings.destroy(&self.pages, s);
        if (left.isString() and size >= 128 and prefix.len >= suffix.len) {
            self.external_since_gc +|= try s.append(self.payloadAllocator(), left.ptr(val.String), suffix, units);
        } else {
            const data = try s.allocate(self.payloadAllocator(), size, false);
            errdefer s.deinit(self.payloadAllocator());
            @memcpy(data[0..prefix.len], prefix);
            @memcpy(data[prefix.len..], suffix);
            if (!s.isInline()) self.external_since_gc +|= size;
            try s.indexLength(self.payloadAllocator(), units);
        }
        self.publish(&s.header);
        if (bucket) |entry| entry.* = s;
        return V.ref(.string, s);
    }

    /// Infallible barrier for stores to a captured binding. The list is
    /// linked through the cells, so generated code can also update it.
    pub inline fn rememberCell(self: *Heap, c: *val.Cell) void {
        if (c.header.revision == 0) return;
        c.header.revision = 0;
        c.old_next = self.old_cells;
        self.old_cells = c;
    }

    pub fn setCell(self: *Heap, target: V, value: V) void {
        const c = target.ptr(val.Cell);
        self.rememberCell(c);
        c.value = value;
    }

    pub fn cell(self: *Heap, value: V) !V {
        try self.reserve(1);
        const c = try self.cells.create(&self.pages);
        c.* = .{ .header = .{ .kind = .cell }, .value = value };
        self.publish(&c.header);
        return V.ref(.cell, c);
    }

    pub fn smallBigint(self: *Heap, n: std.math.big.int.Const) !V {
        try self.reserve(1);
        const big = try self.bigints.create(&self.pages);
        big.* = .{ .header = .{ .kind = .bigint }, .value = .{ .allocator = self.a, .limbs = &big.inline_limbs, .metadata = 1 } };
        @memcpy(big.inline_limbs[0..n.limbs.len], n.limbs);
        big.value.setMetadata(n.positive or n.eqlZero(), n.limbs.len);
        self.publish(&big.header);
        return V.ref(.bigint, big);
    }

    pub fn bigint(self: *Heap, value: std.math.big.int.Managed) !V {
        try self.reserve(1);
        const big = try self.bigints.create(&self.pages);
        errdefer self.bigints.destroy(&self.pages, big);
        const bytes = value.limbs.len * @sizeOf(usize);
        if (self.budget) |b| try b.charge(bytes);
        self.external_since_gc +|= bytes;
        big.* = .{ .header = .{ .kind = .bigint }, .value = value };
        self.publish(&big.header);
        return V.ref(.bigint, big);
    }

    fn destroy(self: *Heap, h: *Header) void {
        switch (h.kind) {
            .literal => unreachable,
            .object => {
                const o: *Object = @alignCast(@fieldParentPtr("header", h));
                o.deinit(self);
                if (o.data == .function) {
                    self.functions.destroy(&self.pages, FunctionRecord.from(o));
                } else if (o.data == .bound) {
                    self.bound_functions.destroy(&self.pages, @fieldParentPtr("base", o.indexed()));
                } else if (o.data == .native) {
                    self.natives.destroy(&self.pages, @fieldParentPtr("base", o.indexed()));
                } else if (o.data == .iterator) {
                    self.iterators.destroy(&self.pages, @fieldParentPtr("base", o.indexed()));
                } else if (auxiliary(o.data)) {
                    self.auxiliary_objects.destroy(&self.pages, @fieldParentPtr("base", o.indexed()));
                } else if (extended(o.data)) {
                    const allocation: *Extended = @fieldParentPtr("base", o.indexed());
                    self.extended_objects.destroy(&self.pages, allocation);
                } else switch (o.header.storage) {
                    .small_array => self.small_arrays.destroy(&self.pages, @fieldParentPtr("base", o.indexed())),
                    .normal, .large_array => if (o.data == .ordinary) self.internal.destroy(&self.pages, o.internal()) else self.indexed.destroy(&self.pages, o.indexed()),
                    .record => self.objects.destroy(&self.pages, @fieldParentPtr("object", o)),
                    .pair => self.pairs.destroy(&self.pages, @fieldParentPtr("object", o)),
                    .record_keys, .function, .interned => unreachable,
                }
            },
            .string, .symbol, .substring => {
                const s: *val.String = @alignCast(@fieldParentPtr("header", h));
                if (h.kind == .symbol) _ = self.symbols.remove(s.data);
                s.deinit(self.payloadAllocator());
                self.strings.destroy(&self.pages, s);
            },
            .cell => self.cells.destroy(&self.pages, @as(*val.Cell, @alignCast(@fieldParentPtr("header", h)))),
            .bigint => {
                const big: *BigInt = @alignCast(@fieldParentPtr("header", h));
                if (big.value.limbs.ptr != big.inline_limbs[0..].ptr) {
                    if (self.budget) |b| b.release(big.value.limbs.len * @sizeOf(usize));
                    big.value.deinit();
                }
                self.bigints.destroy(&self.pages, big);
            },
        }
    }

    pub fn markProgram(self: *Heap, owner: ?*bc.Program) void {
        const unit = owner orelse return;
        if (unit.marked) return;
        unit.marked = true;
        unit.gray_next = self.code_gray;
        self.code_gray = unit;
    }

    fn traceProgram(self: *Heap, unit: *bc.Program) error{OutOfMemory}!void {
        try self.mark(unit.script_hash);
        var templates = unit.templates.valueIterator();
        while (templates.next()) |value| try self.mark(value.*);
        // Minor collections retain every program. Targets and literal
        // names refer only to program memory, never to nursery objects.
        if (self.minor) return;
        self.markProgram(unit.parent);
        // A call target guards compiled code by address. A property cache
        // similarly guards a literal key. Trace both, even across scripts.
        for (unit.references.items) |site| {
            if (site.callTarget()) |code| self.markProgram(code.owner);
            if (site.evalScope()) |scope| if (scope.cached) |code| self.markProgram(code.owner);
            if (site.cache()) |cache| {
                std.debug.assert(site.e == 0);
                for (cache.entries) |entry| {
                    if (entry.shape == 0) break;
                    try self.mark(.{ .bits = entry.key });
                }
                // A symbol is held by its live dictionary descriptor. Never
                // follow weak key bits left by a dead holder after a minor GC.
                const key = V{ .bits = cache.readPrototype().key };
                if (cache.readPrototype().revision != 0 and key.isString()) try self.mark(key);
                if (cache.key.computed.isString()) try self.mark(cache.key.computed);
                if (cache.paths) |paths| try self.mark(.{ .bits = paths.key });
            }
        }
        for (unit.extra.items) |*set| for (set.items()) |code| self.markProgram(code.owner);
    }

    /// All tagged heap pointers begin at a Header. Numeric values and
    /// immediate primitives fall below every reference in NaN-box order.
    inline fn markValue(self: *Heap, v: V) !void {
        comptime {
            for (.{ Object, val.String, val.Cell, BigInt }) |T| std.debug.assert(@offsetOf(T, "header") == 0);
        }
        if (v.bits < @as(u64, @backingInt(val.Tag.string)) << 48) return;
        const h = v.ptr(Header);
        if (h.kind == .literal) {
            self.markProgram(v.ptr(val.String).storage.large.source.owner);
            return;
        }
        if (self.liveHeader(h)) return;
        // Leaves do not need a second visit. Symbols can be ephemeron
        // keys, so keep them on the queue to force another weak-map pass.
        // The debug write-barrier verifier also watches leaf additions.
        if (@import("builtin").mode != .debug and (h.kind == .string or h.kind == .bigint)) {
            h.marked = true;
            return;
        }
        try self.markGray(h);
    }

    inline fn markGray(self: *Heap, h: *Header) !void {
        // Commit the mark only after reserving the pending visit.
        if (self.gray.items.len == self.gray.capacity) try self.gray.ensureUnusedCapacity(self.a, 1);
        self.gray.appendAssumeCapacity(h);
        h.marked = true;
    }

    pub fn mark(self: *Heap, v: V) !void {
        return self.markValue(v);
    }

    pub fn markAll(self: *Heap, values: []const V) !void {
        for (values) |value| try self.markValue(value);
    }

    /// Keep object references separate from the remaining values. Objects
    /// all have the same header kind and need tracing. A string, for
    /// example, may belong to a program or need no visit at all.
    const Lookahead = struct {
        objects: Pending(*Header) = .{},
        others: Pending(V) = .{},

        fn Pending(comptime T: type) type {
            return struct {
                entries: [128]T = undefined,
                cursor: u16 = 0,

                fn items(q: *const @This()) []const T {
                    return q.entries[0..q.cursor];
                }

                inline fn push(q: *@This(), heap: *Heap, item: T) !void {
                    if (q.cursor == q.entries.len) try q.flush(heap);
                    q.entries[q.cursor] = item;
                    q.cursor += 1;
                }

                inline fn markNext(heap: *Heap, item: T) !void {
                    if (T == V) return heap.markValue(item);
                    std.debug.assert(!heap.minor and item.kind == .object);
                    if (!item.marked) try heap.markGray(item);
                }

                fn flush(q: *@This(), heap: *Heap) !void {
                    for (q.items()) |item| try markNext(heap, item);
                    q.cursor = 0;
                }
            };
        }

        fn pending(q: *const Lookahead) bool {
            return q.objects.items().len != 0 or q.others.items().len != 0;
        }

        inline fn push(q: *Lookahead, heap: *Heap, v: V) !void {
            if (v.bits < @as(u64, @backingInt(val.Tag.string)) << 48) return;
            // Prefetch the mark and, for objects, the remaining inline
            // fields. The queues drain before weak keys are processed.
            const h = v.ptr(Header);
            @prefetch(h, .{ .locality = 3, .rw = .write });
            if (!v.isObject()) return q.others.push(heap, v);
            const obj = v.ptr(Object);
            @prefetch(&obj.flags, .{ .locality = 3 });
            @prefetch(&std.mem.asBytes(obj)[@sizeOf(Object) - 1], .{ .locality = 3 });
            try q.objects.push(heap, h);
        }

        fn flush(q: *Lookahead, heap: *Heap) !void {
            try q.objects.flush(heap);
            try q.others.flush(heap);
        }
    };

    /// Plain records and arrays are common enough to trace in the work
    /// loop. Only these two payload types have no other internal edges.
    inline fn visit(self: *Heap, h: *Header, lookahead: anytype) !void {
        if (h.kind == .object) {
            const obj: *Object = @alignCast(@fieldParentPtr("header", h));
            // Marking visits every live young object, including those
            // reached late through weak keys. One is enough to veto a run.
            obj.leaveBatch();
            if (obj.props.layout) |layout| {
                if (obj.data == .ordinary or obj.data == .array) {
                    try self.markValue(obj.proto);
                    if (!obj.isRecord()) {
                        if (obj.fromProgram()) self.markProgram(obj.data.array.owner) else if (obj.itemSlice().len != 0) try self.markAll(obj.itemSlice());
                    }
                    for (obj.props.storage.slots[0..layout.names.len]) |v| {
                        if (comptime @TypeOf(lookahead) == *Lookahead) try lookahead.push(self, v) else try self.markValue(v);
                    }
                    return;
                }
            } else if (obj.deferredArray()) {
                try self.markValue(obj.proto);
                try self.traceDeferredFields(obj, lookahead);
                return;
            }
            return self.trace(obj);
        }
        if (h.kind == .substring) {
            const s: *val.String = @alignCast(@fieldParentPtr("header", h));
            return self.markValue(V.ref(.string, s.storage.view.root));
        }
        if (h.kind == .cell) {
            const capture: *val.Cell = @alignCast(@fieldParentPtr("header", h));
            try self.markValue(capture.value);
        }
    }

    // The shared field description and the array constants both belong
    // to the program. The other field values belong to this instance.
    inline fn traceDeferredFields(self: *Heap, obj: *Object, lookahead: anytype) !void {
        const field = &obj.props.storage.dict.?.array_field;
        self.markProgram(field.code.?.owner);
        for (obj.inlineSlots()[0..field.layout.names.len]) |v| {
            if (comptime @TypeOf(lookahead) == *Lookahead) try lookahead.push(self, v) else try self.markValue(v);
        }
    }

    fn trace(self: *Heap, obj: *Object) !void {
        try self.mark(obj.proto);
        if (obj.fromProgram()) {
            self.markProgram(obj.data.array.owner);
        } else if (obj.data == .registry) {
            try self.mark(obj.data.registry.callback);
            var i: usize = 1;
            while (i < obj.itemSlice().len) : (i += 3) try self.mark(obj.itemSlice()[i]);
        } else if (obj.data != .weak_map and obj.data != .weak_set) try self.markAll(obj.itemSlice());
        if (obj.props.layout) |layout| {
            try self.markAll(obj.props.storage.slots[0..layout.names.len]);
        } else if (obj.props.callable()) |record| {
            try self.markAll(record.live());
        } else if (obj.deferredArray()) {
            try self.traceDeferredFields(obj, {});
        } else if (obj.props.storage.dict) |dict| for (dict.values()) |p| {
            try self.mark(p.value);
            try self.mark(p.get);
            try self.mark(p.set);
            try self.mark(p.symbol);
        };
        switch (obj.data) {
            .function => |f| {
                self.markProgram(f.code.owner);
                try self.markAll(f.context.captures);
                try self.mark(f.context.lexical_this);
                try self.mark(f.context.lexical_target);
                try self.mark(f.context.super_owner);
                try self.mark(f.context.home);
            },
            .async_array => |s| try s.mark(self),
            .wasm_instance => |s| try s.mark(self),
            .wasm_global => |g| try g.mark(self),
            .wasm_memory => |m| try self.mark(m.buffer),
            .wasm_table => |t| try self.mark(t.owner),
            .wasm_tag => |t| try self.mark(t.owner),
            .wasm_exception => |e| try e.mark(self),
            .wasm_aggregate => |a| try a.mark(self),
            .wasm_suspending => |fun| try self.mark(fun),
            .wasm_continuation => |c| try c.mark(self),
            .buffer => |b| try self.markAll(&.{ b.wasm_memory, b.detach_key }),
            .native => |n| try self.mark(n.data),
            .boxed => |v| try self.mark(v),
            .view => |view| try self.mark(view.buffer),
            .bound => |b| {
                try self.mark(b.target);
                try self.mark(b.receiver);
            },
            .helper => |h| {
                try self.mark(h.source);
                try self.mark(h.callback);
                try self.mark(h.inner);
            },
            .iterator => |it| {
                try self.mark(it.target);
                try self.mark(it.next_method);
                try self.mark(it.extra);
                // Iterator indices must remain valid across a collection.
                if (!it.done) switch (it.kind) {
                    .map_keys, .map_values, .map_entries, .set_values, .set_entries => Object.from(it.target).collection().pin(self.collections + 1),
                    else => {},
                };
            },
            .generator => |g| {
                try self.mark(g.callee);
                try self.mark(g.promise);
                try self.markAll(g.args);
                try self.markAll(g.registers);
            },
            .intl => |s| try self.markAll(&.{ s.locale_id, s.config, s.bound, s.input, s.extra }),
            .regexp => |re| self.markProgram(re.unit),
            .promise => |p| try self.mark(p.result),
            .capability => |p| try self.markAll(&.{ p.promise, p.on_value, p.on_error }),
            .proxy => |p| {
                try self.mark(p.handler);
                try self.mark(p.target);
            },
            else => {},
        }
    }

    fn drain(self: *Heap) !void {
        // The old generation spans at least tens of megabytes here. A
        // large nursery can still contain mostly short-lived allocations.
        if (self.minor or self.old_count < 256 * 1024) return self.drainWork(null);
        var queue = Lookahead{};
        return self.drainWork(&queue);
    }

    fn drainWork(self: *Heap, lookahead: anytype) !void {
        while (true) {
            if (self.code_gray) |unit| {
                self.code_gray = unit.gray_next;
                unit.gray_next = null;
                try self.traceProgram(unit);
                continue;
            }
            if (self.gray.pop()) |h| {
                try self.visit(h, lookahead);
                continue;
            }
            if (comptime @TypeOf(lookahead) == *Lookahead) {
                if (lookahead.pending()) {
                    try lookahead.flush(self);
                    continue;
                }
            }
            break;
        }
    }

    fn weakEntries(self: *Heap, prune: bool) !void {
        for (self.weak_tables.items) |obj| {
            if (!self.liveHeader(&obj.header) or (!prune and obj.data == .weak_set)) continue;
            var i: usize = 0;
            while (i < obj.itemSlice().len) : (i += 2) {
                const key = obj.itemSlice()[i];
                if (key.is(V.empty)) continue;
                const live = self.liveKey(key);
                if (!prune and live) {
                    try self.mark(obj.itemSlice()[i + 1]);
                } else if (prune and !live) {
                    const removed = obj.collection().remove(obj.itemSlice(), key);
                    std.debug.assert(removed);
                }
            }
        }
    }

    fn liveHeader(self: *const Heap, h: *const Header) bool {
        return h.marked or (self.minor and h.old);
    }
    fn liveKey(self: *const Heap, key: V) bool {
        return if (key.isObject()) self.liveHeader(&Object.from(key).header) else key.tag() == .symbol and self.liveHeader(&key.ptr(val.String).header);
    }

    fn clearWeakReferences(self: *Heap, queue: ?*std.ArrayList(V)) !void {
        // A queued registry is weak. Discard dead entries before sweeping
        // so a later task never observes a reused pool slot.
        if (queue) |pending| {
            var keep: usize = 0;
            for (pending.items) |v| {
                if (!self.liveKey(v)) continue;
                pending.items[keep] = v;
                keep += 1;
            }
            pending.items.len = keep;
        }
        var remaining = self.weak_references.items.len;
        while (remaining != 0) {
            remaining -= 1;
            const obj = self.weak_references.items[remaining];
            if (!self.liveHeader(&obj.header)) continue;
            switch (obj.data) {
                .weak_ref => |*ref| if (!self.liveKey(ref.*)) {
                    ref.* = V.undef;
                },
                .registry => |*registry| {
                    const cells = obj.itemSlice();
                    var i: usize = 0;
                    while (i < cells.len) : (i += 3) {
                        if (!self.liveKey(cells[i + 2])) cells[i + 2] = V.undef;
                        if (!self.liveKey(cells[i])) {
                            cells[i] = V.empty;
                            if (!registry.queued) {
                                const pending = queue orelse continue;
                                try pending.append(self.a, obj.valueOf());
                                registry.queued = true;
                            }
                        }
                    }
                },
                else => {},
            }
        }
    }

    const min_nursery = 4096;
    const max_nursery = 32 * 1024;
    const bytes_per_entry = 64;
    const max_external = 16 * 1024 * 1024;
    const usual_minors = 8;
    const external_limit = 8 * 1024 * 1024;

    pub fn canCollectYoung(self: *const Heap) bool {
        if (self.old_count == 0 or self.live >= self.major_limit) return false;
        if (self.minors_since_major < usual_minors) return true;
        // A large stable graph or a stream of short-lived batches can
        // repeatedly trace the same old owners. Defer a full trace only
        // while both promotions and external growth are low.
        // Allow roughly two allocations per old object between majors on
        // large graphs. Count external bytes separately and keep both
        // caps finite even when an old graph stays live indefinitely.
        const minors = std.math.clamp(self.old_count / (max_nursery / 2), 24, 192);
        const bytes = std.math.clamp(self.old_count *| 16, external_limit, 64 * 1024 * 1024);
        return self.target_interval == 0 and self.budget == null and
            self.minors_since_major < minors and
            self.old_count < self.promotion_limit and
            self.external_in_minors +| self.external_since_gc < bytes;
    }

    fn rescanOwner(self: *Heap, obj: *Object) !bool {
        std.debug.assert(obj.header.old and !obj.flags.clean);
        self.rescanned += 1;
        self.rescanned_items +|= obj.itemSlice().len;
        try self.trace(obj);
        // Aging can leave young children in the nursery.
        if (self.age_survivors or !obj.trackable()) return true;
        obj.flags.clean = true;
        return false;
    }

    pub fn beginCollection(self: *Heap, set: *Remembered, young_only: bool, age_survivors: bool) !void {
        std.debug.assert(!age_survivors or young_only);
        self.minor = young_only;
        // A small old generation can afford more nursery collections.
        // Give its short-lived survivors one more cycle before promotion:
        // always on the smallest heaps, on every other minor above that.
        // An owner stays on the list while its children age. After reading
        // large arrays again, promote once to take them off the list.
        self.age_survivors = age_survivors or (young_only and self.batch_nursery and self.repeatedBatches()) or
            (young_only and self.target_interval == 0 and self.budget == null and self.old_count < max_nursery and ((self.old_count < min_nursery and self.rescanned_items < min_nursery) or self.minors_since_major & 1 != 0));
        self.rescanned_items = 0;
        if (young_only) {
            try set.traceIndices(self);
            // Only cells written since the last collection are listed.
            var current = self.old_cells;
            while (current) |c| : (current = c.old_next) {
                self.rescanned += 1;
                try self.mark(c.value);
            }
        }
        if (!young_only) {
            // The sweep will record only surviving owners.
            set.indices.clearRetainingCapacity();
            set.owners.clearRetainingCapacity();
            set.overflow = false;
            return;
        }
        if (set.overflow) {
            set.owners.clearRetainingCapacity();
            set.overflow = false;
            errdefer set.overflow = true;
            for (self.members[0..self.old_count]) |h| {
                if (h.kind != .object) continue;
                const obj: *Object = @alignCast(@fieldParentPtr("header", h));
                if (!obj.flags.clean and try self.rescanOwner(obj)) set.record(obj);
            }
            return;
        }
        var keep: usize = 0;
        errdefer set.overflow = true;
        for (set.owners.items) |obj| {
            if (try self.rescanOwner(obj)) {
                set.owners.items[keep] = obj;
                keep += 1;
            }
        }
        set.owners.items.len = keep;
    }

    /// Marking can run out of memory while growing the worklist or
    /// queuing a finalizer. Nothing has been swept yet. Reset all marks,
    /// including leaves that never entered the worklist. A nursery scan
    /// may already have marked owners clean in anticipation of promotion,
    /// or a major collection may have discarded the remembered set.
    pub fn abortMark(self: *Heap, set: *Remembered) void {
        self.gray.clearRetainingCapacity();
        self.code_gray = null;
        for (self.members[0..self.live]) |h| {
            h.marked = false;
            if (h.old and h.kind == .object) {
                const obj: *Object = @alignCast(@fieldParentPtr("header", h));
                obj.flags.clean = false;
            }
        }
        // Reuse the allocation-free fallback for a full remembered set.
        set.indices.clearRetainingCapacity();
        set.owners.clearRetainingCapacity();
        set.overflow = true;
        self.minor = false;
        self.age_survivors = false;
    }

    fn promote(self: *Heap, h: *Header) void {
        if (!h.old) {
            self.promoted += 1;
            h.old = true;
        }
        switch (h.kind) {
            .object => {
                const o: *Object = @alignCast(@fieldParentPtr("header", h));
                if (o.flags.clean) return;
                // An object promoted on its second pass can point to
                // younger survivors. Trace it on the next pass as well.
                o.flags.clean = !self.age_survivors and o.trackable();
                if (!o.flags.clean and o.realm != null) o.enqueue();
            },
            .cell => {
                const c: *val.Cell = @alignCast(@fieldParentPtr("header", h));
                // This pass also promotes the value unless it is aging the
                // nursery. In that case scan the cell again next time.
                c.header.revision = 1;
                if (self.age_survivors) self.rememberCell(c);
            },
            // Immutable views can only refer to a root of the same or an
            // older generation. No remembered-set entry is needed.
            else => {},
        }
    }

    /// Debug builds check the remembered set independently at each
    /// nursery collection. A clean object must not retain an unmarked
    /// nursery allocation. Sweep has not reclaimed any storage yet.
    fn verifyOld(self: *Heap) !void {
        for (self.members[0..self.old_count]) |h| {
            std.debug.assert(h.old);
            if (h.kind == .cell) {
                const c: *val.Cell = @alignCast(@fieldParentPtr("header", h));
                if (c.header.revision != 0) {
                    try self.mark(c.value);
                    std.debug.assert(self.gray.items.len == 0 and self.code_gray == null);
                }
            }
            if (h.kind != .object) continue;
            const o: *Object = @alignCast(@fieldParentPtr("header", h));
            if (o.flags.clean) {
                std.debug.assert(o.trackable());
                try self.trace(o);
                std.debug.assert(self.gray.items.len == 0 and self.code_gray == null);
            }
        }
    }

    // Developer-only inspection. Walk the allocation index without
    // marking anything. Querying a weak target must not keep it alive.
    fn validReference(self: *const Heap, value: V) bool {
        if (value.isNumber() or value.tag() == .primitive) return true;
        const h = value.ptr(Header);
        if (value.isString() and h.kind == .literal) return true;
        const index = std.mem.findScalar(*Header, self.members[0..self.live], h) orelse return false;
        if (self.realm != null and h.old != (index < self.old_count)) return false;
        return switch (value.tag()) {
            .object => h.kind == .object,
            .string => h.kind == .string or h.kind == .substring,
            .bigint => h.kind == .bigint,
            .cell => h.kind == .cell,
            .symbol => h.kind == .symbol,
            else => false,
        };
    }

    pub fn verifyObject(self: *const Heap, value: V) bool {
        if (!self.validReference(value)) return false;
        if (!value.isObject()) return true;
        const obj = Object.from(value);
        switch (obj.header.storage) {
            .interned => return false,
            .function => if (obj.data != .function) return false,
            .record_keys => if (obj.data != .iterator or obj.data.iterator.kind != .enumerate or !obj.data.iterator.next_method.isObject() or !obj.data.iterator.extra.isNumber()) return false,
            .normal => if (obj.data == .array or obj.data == .function) return false,
            .record, .pair => if (obj.data != .ordinary) return false,
            .small_array, .large_array => if (obj.data != .array) return false,
        }
        if (obj.elementStorage() == .embedded or obj.elementStorage() == .numeric_inline) {
            if (obj.header.storage != .small_array or obj.itemSlice().ptr != obj.localSlots()) return false;
        }
        if (!self.validReference(obj.proto)) return false;
        if (obj.props.layout) |layout| {
            if (obj.shape != shapes.array and obj.shape != layout.id) return false;
            if (shapes.inlineSlots(layout.id)) {
                if (obj.data != .ordinary) return false;
                const fields = obj.inlineSlots();
                if (layout.capacity() > fields.len or layout.names.len > layout.capacity() or obj.props.storage.slots != fields.ptr) return false;
            }
        } else if (obj.shape != shapes.dictionary and obj.shape != shapes.array) return false;
        if (obj.props.descriptions()) |fields| {
            if (fields.len != obj.props.count()) return false;
            for (fields) |d| if (d.accessor or !d.symbol.is(V.undef)) return false;
        }
        for (obj.props.keys(), 0..) |key, i| {
            if (obj.props.getIndex(key) != i) return false;
            const d = obj.props.at(i);
            for ([_]V{ d.symbol, d.value, d.get, d.set }) |v| if (!self.validReference(v)) return false;
        }
        if (!obj.isRecord() and obj.itemSlice().len > obj.itemList().capacity) return false;
        for (obj.itemSlice()) |v| if (!self.validReference(v)) return false;
        return true;
    }

    pub fn sweep(self: *Heap) !void {
        try self.finishMark(null);
        self.reclaim();
    }

    pub fn finishMark(self: *Heap, queue: ?*std.ArrayList(V)) !void {
        // Each newly reachable WeakMap value may keep another weak key
        // alive. Reach a fixed point before removing entries or freeing keys.
        while (true) {
            try self.drain();
            try self.weakEntries(false);
            if (self.gray.items.len == 0 and self.code_gray == null) break;
        }
        if (self.minor and @import("builtin").mode == .debug) try self.verifyOld();
        try self.weakEntries(true);
        try self.clearWeakReferences(queue);
    }

    fn retainWeakOwners(self: *Heap, owners: *std.ArrayList(*Object)) void {
        var live: usize = 0;
        for (owners.items) |obj| {
            if (!self.liveHeader(&obj.header)) continue;
            owners.items[live] = obj;
            live += 1;
        }
        owners.items.len = live;
    }

    const Records = @import("pool.zig").PoolWithMetadata(Wide, FreshRecords);
    const Pairs = @import("pool.zig").PoolWithMetadata(Pair, FreshRecords);

    // A call to createBatch publishes consecutive slots as consecutive
    // entries. Record a few such runs per page, only until the next sweep
    // can compact the index. A live record or a property allocation
    // cancels the shortcut for the entire page. Extra runs take the
    // checked path, so a full list cannot block allocation.
    const FreshRecords = struct {
        epoch: u64 = 0,
        count: u8 = 0,
        runs: [3]struct { end: usize, len: usize } = undefined,

        fn append(page: *FreshRecords, epoch: u64, end: usize, len: usize) void {
            if (page.epoch != epoch) {
                page.count = 0;
                page.epoch = epoch;
            }
            if (page.count == page.runs.len) return;
            page.runs[page.count] = .{ .end = end, .len = len };
            page.count += 1;
        }

        fn preceding(page: *FreshRecords, epoch: u64, end: usize) usize {
            if (page.epoch != epoch) return 0;
            while (page.count > 0) {
                const last = page.runs[page.count - 1];
                if (last.end < end) break;
                page.count -= 1;
                if (last.end == end) return last.len - 1;
            }
            return 0;
        }
    };

    // The unvisited prefix of the allocation index bounds each release,
    // including at the young generation boundary.
    const DeadRecords = struct {
        entries: []const *Header,
        preceding: usize,

        fn embedded(obj: *const Object) bool {
            return obj.isRecord() and (shapes.inlineSlots(obj.shape) or obj.deferredArray());
        }

        pub fn takeSuffix(run: *DeadRecords, slots: anytype) usize {
            const limit = @min(slots.len, run.entries.len);
            if (run.preceding != 0 and run.preceding <= limit) {
                // Verify the full proof independently in checked builds.
                if (std.debug.runtime_safety) {
                    const batch = slots[slots.len - run.preceding ..];
                    for (batch, run.entries[run.entries.len - batch.len ..]) |*rec, h| {
                        const obj = &rec.object;
                        std.debug.assert(h == &obj.header and obj.array_flags.fresh_batch);
                        std.debug.assert(!h.marked and embedded(obj));
                    }
                }
                return run.preceding;
            }
            var n: usize = 0;
            while (n < limit) : (n += 1) {
                const obj = &slots[slots.len - 1 - n].object;
                if (run.entries[run.entries.len - 1 - n] != &obj.header) break;
                if (obj.header.marked or !embedded(obj)) break;
            }
            return n;
        }
    };

    inline fn prefetchSweep(self: *Heap, first: usize, i: usize) void {
        // Decisions about promotion and batched reclamation use both the
        // header and the shape. Keep speculative reads inside an aligned
        // page even when this entry is a much smaller string or cell.
        if (i - first >= 48) {
            const ahead = self.members[i - 48];
            @prefetch(ahead, .{ .locality = 3, .rw = .write });
            const mask = @sizeOf(@import("pool.zig").Pages.Block) - 1;
            const address = @intFromPtr(ahead);
            if (address & mask <= mask - @offsetOf(Object, "shape"))
                @prefetch(@as(*const u8, @ptrFromInt(address + @offsetOf(Object, "shape"))), .{ .locality = 3 });
        }
    }

    // Return the number of adjacent entries consumed. At shutdown every
    // entry is dead, and the same page and ownership checks still apply.
    inline fn releaseDead(self: *Heap, h: *Header, first: usize, i: usize, comptime traced: bool) usize {
        if (h.kind == .object) {
            const obj: *Object = @alignCast(@fieldParentPtr("header", h));
            if (DeadRecords.embedded(obj)) {
                var run = DeadRecords{
                    .entries = self.members[first..i],
                    .preceding = if (traced and obj.array_flags.fresh_batch)
                        obj.batchPage().preceding(self.collections, i + 1)
                    else
                        0,
                };
                if (obj.header.storage == .pair) return self.pairs.destroyBatch(&self.pages, @fieldParentPtr("object", obj), &run);
                return self.objects.destroyBatch(&self.pages, @fieldParentPtr("object", obj), &run);
            }
        }
        self.destroy(h);
        return 1;
    }

    pub fn reclaim(self: *Heap) void {
        // Only compact after successful marking. Every pointer removed here
        // will become invalid as the corresponding pool slot is recycled.
        self.retainWeakOwners(&self.weak_tables);
        self.retainWeakOwners(&self.weak_references);
        @memset(&self.small_strings, null);
        @memset(&self.key_slots, .{});
        @memset(&self.dictionary_slots, .{});
        @memset(&self.enumeration_keys, .{});
        self.enumeration_record = null;
        // Sweep in reverse allocation order so whole dead runs can be
        // returned to a pool. Survivors accumulate at the high end, never
        // overwriting an unvisited entry. Only index entries move.
        const first = if (self.minor) self.old_count else 0;
        const mature = if (self.age_survivors) self.survivor_end else self.live;
        // Marking has succeeded. Every reachable value of a listed cell will
        // be old after this sweep, except while aging the nursery.
        if (!self.age_survivors) {
            var current = self.old_cells;
            while (current) |c| : (current = c.old_next) c.header.revision = 1;
            self.old_cells = null;
        }
        var young: usize = 0;
        var i = self.live;
        var write = self.live;
        while (i > first) {
            i -= 1;
            self.prefetchSweep(first, i);
            const h = self.members[i];
            if (h.marked) {
                if (i >= mature) {
                    young += 1;
                } else if (self.realm != null) self.promote(h);
                h.marked = false;
                write -= 1;
                if (write != i) self.members[write] = h;
                continue;
            }
            i -= self.releaseDead(h, first, i, true) - 1;
        }
        const dead = write - first;
        if (dead != 0) std.mem.copyForwards(*Header, self.members[first..], self.members[write..self.live]);
        self.live -= dead;
        self.freed += dead;
        self.old_count = self.live - young;
        self.survivor_end = self.live;
        if (!self.minor and self.members.len > 4 *| @max(8192, self.live)) {
            const keep = @max(8192, self.live +| 4096);
            if (self.a.remap(self.members, keep)) |smaller| self.members = smaller;
        }
        self.collections += 1;
        if (self.minor) {
            self.external_in_minors +|= self.external_since_gc;
            self.minor_collections += 1;
            self.minors_since_major +|= 1;
        } else {
            self.external_in_minors = 0;
            self.major_limit = @max(self.live +| 32768, self.live *| 2);
            self.promotion_limit = self.live +| @min(self.live / 4, 32768);
            self.minors_since_major = 0;
            self.pages.decay();
        }
        self.external_since_gc = 0;
        self.scheduleCollection(0);
        if (self.minor and !self.age_survivors) self.adjustForSurvival(first, dead);
        // A large result may stay reachable just until the next call
        // replaces it. Allow a second pass only after measuring low
        // survival. Reconsider after every collection and keep the
        // normal byte threshold and major collection limit.
        self.batch_nursery = self.repeatedBatches() and self.live < 4 * min_nursery and
            (if (self.minor) self.live - first <= dead / 3 else self.batch_nursery and self.live <= min_nursery);
        if (self.batch_nursery) self.threshold = self.live +| 3 * min_nursery;
        self.batch_records = 0;
        self.age_survivors = false;
        self.minor = false;
    }

    fn repeatedBatches(self: *const Heap) bool {
        return self.batch_records >= min_nursery / 2 and self.target_interval == 0 and self.budget == null;
    }

    // When nearly a whole nursery survives, repeatedly tracing and
    // promoting it saves little. Combine the remaining allocation space
    // of a normal sequence of minors into one interval ending in a major.
    // Keep both the existing major limit and the external pressure check.
    fn adjustForSurvival(self: *Heap, first: usize, dead: usize) void {
        const span = usual_minors * max_nursery;
        if (first < span or self.target_interval != 0 or self.budget != null or
            self.external_in_minors >= external_limit) return;
        const promoted = self.live - first;
        if (promoted < 3 * max_nursery / 4 or dead > promoted / 8) return;
        const remaining: usize = usual_minors -| self.minors_since_major;
        // A sweep has already reclaimed part of this nursery.
        // Use the observed number of survivors to bound the combined
        // interval while keeping the major and external limits.
        const sample: usize = max_nursery - (max_nursery -| promoted) / 2;
        const space = (remaining + 1) * sample;
        self.major_limit = @min(self.major_limit, first +| space);
        self.threshold = @max(self.threshold, self.major_limit);
    }

    /// An explicit count applies once. Later collections return to the
    /// configured allocation interval or the adaptive nursery size.
    pub fn scheduleCollection(self: *Heap, after: usize) void {
        const interval = if (self.target_interval == 0) std.math.clamp(@max(self.live / 8, @min(self.live / 4, 2 * min_nursery)), min_nursery, max_nursery) else self.target_interval;
        self.threshold = self.live +| (if (after == 0) interval else after);
        // A few string builders or typed arrays can grow much faster than
        // the allocation count. Scale external growth with the last live
        // set so that a small heap can reclaim those buffers promptly.
        self.byte_threshold = if (after != 0 or self.target_interval != 0 or self.budget != null)
            max_external
        else
            @min(max_external, @max(min_nursery, self.live) *| bytes_per_entry);
    }
};

test "external growth follows the live set unless collection timing is explicit" {
    const a = std.testing.allocator;
    var heap = Heap{ .a = a, .pages = .{ .a = a } };
    defer heap.deinit();
    const initial = Heap.min_nursery * Heap.bytes_per_entry;
    try std.testing.expectEqual(initial, heap.byte_threshold);
    heap.live = 3 * Heap.min_nursery;
    heap.scheduleCollection(0);
    try std.testing.expectEqual(initial * 3, heap.byte_threshold);
    heap.scheduleCollection(8);
    try std.testing.expectEqual(Heap.max_external, heap.byte_threshold);
    heap.target_interval = 100;
    heap.scheduleCollection(0);
    try std.testing.expectEqual(Heap.max_external, heap.byte_threshold);
    heap.target_interval = 0;
    heap.live = Heap.max_external / Heap.bytes_per_entry + 1;
    heap.scheduleCollection(0);
    try std.testing.expectEqual(Heap.max_external, heap.byte_threshold);
    heap.live = 0;
    heap.scheduleCollection(0);
    try std.testing.expectEqual(initial, heap.byte_threshold);
    var budget = Budget{ .parent = a, .limit = 1 << 20 };
    heap.setBudget(&budget);
    try std.testing.expectEqual(Heap.max_external, heap.byte_threshold);
    heap.scheduleCollection(0);
    try std.testing.expectEqual(Heap.max_external, heap.byte_threshold);
}

test "bound functions and iterators charge their own slots until reclaimed" {
    const a = std.testing.allocator;
    var budget = Budget{ .parent = a, .limit = 4096 };
    var heap = Heap{ .a = a, .pages = .{ .a = a } };
    defer heap.deinit();
    heap.setBudget(&budget);

    const bound = try heap.boundFunction(V.nil, V.undef, V.nil);
    const kept = Object.from(bound).allocationSize();
    try std.testing.expectEqual(@sizeOf(BoundRecord), kept);
    try std.testing.expectEqual(kept, budget.used);
    const it = try heap.object(V.nil, .{ .iterator = .{ .target = bound, .kind = .values } });
    try std.testing.expectEqual(@sizeOf(IteratorRecord), Object.from(it).allocationSize());
    try std.testing.expectEqual(kept + @sizeOf(IteratorRecord), budget.used);
    try heap.mark(bound);
    try heap.sweep();
    try std.testing.expectEqual(kept, budget.used);
    try heap.sweep();
    try std.testing.expectEqual(0, budget.used);

    budget.limit = @min(@sizeOf(BoundRecord), @sizeOf(IteratorRecord)) - 1;
    try std.testing.expectError(error.OutOfMemory, heap.boundFunction(V.nil, V.undef, V.nil));
    try std.testing.expectError(error.OutOfMemory, heap.iteratorRecord(V.nil, .{ .target = V.undef, .kind = .values }));
    try std.testing.expectEqual(0, heap.live);
    try std.testing.expectEqual(0, budget.used);
}

test "compact descriptor tracks bound name length independently of mutation" {
    if (@sizeOf(usize) == 8) try std.testing.expectEqual(5 * @sizeOf(V), @sizeOf(Descriptor));
    var d: Descriptor = .{};
    d.metadata.bound_prefixes = std.math.maxInt(u31);
    d.metadata.bound_prefixes +|= 1;
    try std.testing.expect(!d.metadata.changed);
    d.metadata.changed = true;
    try std.testing.expectEqual(std.math.maxInt(u31), d.metadata.bound_prefixes);
    d.metadata.bound_prefixes = 0;
    try std.testing.expect(d.metadata.changed);
}

test "mark/sweep retains reachable cycles and collects unreachable cycles" {
    var heap = Heap{ .a = std.testing.allocator, .pages = .{ .a = std.testing.allocator } };
    defer heap.deinit();
    const first = try heap.object(V.nil, .ordinary);
    const second = try heap.object(first, .array);
    try Object.from(first).put(heap.a, "x", .{ .value = second });
    try heap.mark(first);
    try heap.sweep();
    try std.testing.expectEqual(2, heap.live);
    try heap.sweep();
    try std.testing.expectEqual(0, heap.live);
}

test "a weak concatenation cache checks the entire result and is cleared by sweep" {
    var h = Heap{ .a = std.testing.allocator, .pages = .{ .a = std.testing.allocator } };
    defer h.deinit();
    const a = try h.string("prefix-", false);
    const first = try h.concatenate(a, a.bytes(), "long text A with a common tail");
    const same = try h.concatenate(a, a.bytes(), "long text A with a common tail");
    try std.testing.expect(first.is(same));
    const different = try h.concatenate(a, a.bytes(), "long text B with a common tail");
    try std.testing.expectEqualStrings("prefix-long text B with a common tail", different.bytes());
    try std.testing.expectEqualStrings("prefix-long text A with a common tail", first.bytes());
    try h.mark(first);
    try h.sweep();
    try std.testing.expectEqual(1, h.live);
    for (h.small_strings) |entry| try std.testing.expect(entry == null);
    try std.testing.expectEqualStrings("prefix-long text A with a common tail", first.bytes());
}

test "private string growth preserves prefixes on both allocation failures" {
    var fail = std.testing.FailingAllocator.init(std.testing.allocator, .{});
    var heap = Heap{ .a = fail.allocator(), .pages = .{ .a = fail.allocator() } };
    defer heap.deinit();
    const a = try heap.string("prefix-", false);
    const b = try heap.string("final", false);
    const c = try heap.string("12345678901234567890", false);
    const result = try heap.appendPrivate(a, b, false);
    const same = try heap.string("prefix-final", false);
    try std.testing.expect(!same.is(result));
    try std.testing.expect(heap.live == 5);

    inline for (.{ "prefix-final", "prefix-final12345678901234567890" }) |prior| {
        const external = heap.external_since_gc;
        fail.fail_index = fail.alloc_index;
        fail.resize_fail_index = fail.resize_index;
        try std.testing.expectError(error.OutOfMemory, heap.appendPrivate(result, c, true));
        try std.testing.expectEqual(external, heap.external_since_gc);
        try std.testing.expectEqualStrings(prior, result.bytes());
        try std.testing.expectEqual(prior.len, result.ptr(val.String).length);
        fail.fail_index = std.math.maxInt(usize);
        fail.resize_fail_index = std.math.maxInt(usize);
        try std.testing.expect(result.is(try heap.appendPrivate(result, c, true)));
        try std.testing.expectEqualStrings(prior ++ "12345678901234567890", result.bytes());
        try std.testing.expectEqualStrings("prefix-final", same.bytes());
    }
    try heap.mark(result);
    try heap.sweep();
    try std.testing.expectEqual(1, heap.live);
    try std.testing.expectEqual(52, result.bytes().len);
}

test "long private appends preserve shared prefixes and survive index allocation failure" {
    var fail = std.testing.FailingAllocator.init(std.testing.allocator, .{});
    var heap = Heap{ .a = fail.allocator(), .pages = .{ .a = fail.allocator() } };
    defer heap.deinit();
    const ascii: [128]u8 = @splat('x');
    const eight = "éééééééé";
    const wide = eight ++ eight ++ eight ++ eight;
    const a = try heap.string(&ascii, false);
    const b = try heap.string("y", false);
    const c = try heap.string(wide, false);
    const prefix = try heap.appendPrivate(a, b, false);
    const result = try heap.appendPrivate(prefix, b, false);
    const s = result.ptr(val.String);
    const buffer = s.storage.large.source.buffer.?;
    try std.testing.expectEqual(2, buffer.refs);

    const external = heap.external_since_gc;
    fail.fail_index = fail.alloc_index;
    try std.testing.expectError(error.OutOfMemory, heap.appendPrivate(result, c, true));
    try std.testing.expectEqual(external, heap.external_since_gc);
    try std.testing.expectEqual(130, buffer.used);
    try std.testing.expectEqual(130, s.length);
    try std.testing.expectEqualStrings(&ascii ++ "yy", s.data);
    fail.fail_index = std.math.maxInt(usize);
    try std.testing.expect(result.is(try heap.appendPrivate(result, c, true)));
    try std.testing.expectEqual(162, s.length);
    try std.testing.expectEqual(190, s.offset(160));

    // Crossing the buffer boundary needs a new owner, bytes and index.
    // The old value is still a root even if any one of them fails.
    try heap.mark(result);
    for (0..3) |i| {
        fail.fail_index = fail.alloc_index + i;
        try std.testing.expectError(error.OutOfMemory, heap.appendPrivate(result, c, true));
        try std.testing.expectEqual(2, buffer.refs);
        try std.testing.expectEqual(194, buffer.used);
        try std.testing.expectEqualStrings("yéé", s.slice(129, 132));
    }
    fail.fail_index = std.math.maxInt(usize);
    try std.testing.expect(result.is(try heap.appendPrivate(result, c, true)));
    try std.testing.expectEqual(1, buffer.refs);
    try std.testing.expectEqualStrings(&ascii ++ "y", prefix.bytes());
    try heap.sweep();
    try std.testing.expectEqual(1, heap.live);
    try std.testing.expectEqualStrings(&ascii ++ "yy" ++ wide ++ wide, s.data);
    try std.testing.expectEqual(192, s.unitsBefore(254));
}

test "allocation index growth failure leaves the live heap intact" {
    var fail = std.testing.FailingAllocator.init(std.testing.allocator, .{});
    var heap = Heap{ .a = fail.allocator(), .pages = .{ .a = fail.allocator() } };
    defer heap.deinit();
    const anchor = try heap.string("retained", false);
    while (heap.live < heap.members.len) _ = try heap.cell(anchor);
    const n = heap.live;
    const last = heap.members[n - 1];
    fail.fail_index = fail.alloc_index;
    fail.resize_fail_index = fail.resize_index;
    try std.testing.expectError(error.OutOfMemory, heap.plain(V.nil, .ordinary));
    try std.testing.expectEqual(n, heap.live);
    try std.testing.expectEqual(last, heap.members[n - 1]);
    fail.fail_index = std.math.maxInt(usize);
    fail.resize_fail_index = std.math.maxInt(usize);
    const linked = try heap.cell(anchor);
    try heap.mark(linked);
    try heap.sweep();
    try std.testing.expectEqual(2, heap.live);
    try std.testing.expectEqual(&anchor.ptr(val.String).header, heap.members[0]);
    try std.testing.expectEqual(&linked.ptr(val.Cell).header, heap.members[1]);
    try std.testing.expectEqualStrings("retained", linked.ptr(val.Cell).value.bytes());
    try heap.sweep();
    try std.testing.expectEqual(0, heap.live);
}

test "extra nursery cycles require stable old and external storage" {
    const a = std.testing.allocator;
    const expect = std.testing.expect;
    var heap = Heap{ .a = a, .pages = .{ .a = a } };
    defer heap.deinit();
    const count = 16 * 1024;
    for (0..count) |i| try heap.mark(try heap.cell(V.int(i)));
    try heap.sweep();
    try std.testing.expectEqual(count, heap.old_count);
    try std.testing.expectEqual(count + count / 4, heap.promotion_limit);
    heap.minors_since_major = 8;
    try expect(heap.canCollectYoung());
    heap.target_interval = 100;
    try expect(!heap.canCollectYoung());
    heap.target_interval = 0;
    var budget = Budget{ .parent = a, .limit = 1 << 24 };
    heap.budget = &budget;
    try expect(!heap.canCollectYoung());
    heap.budget = null;
    heap.minors_since_major = 24;
    try expect(!heap.canCollectYoung());
    heap.minors_since_major = 23;
    heap.external_in_minors = 7 * 1024 * 1024;
    try expect(heap.canCollectYoung());
    heap.external_since_gc = 1024 * 1024;
    try expect(!heap.canCollectYoung());
    heap.external_since_gc = 0;
    heap.promotion_limit = heap.old_count;
    try expect(!heap.canCollectYoung());
    try heap.sweep();
    try std.testing.expectEqual(0, heap.external_in_minors);
    try expect(!heap.canCollectYoung());
}

test "a small old generation defers full collections within the same bounds" {
    const a = std.testing.allocator;
    var heap = Heap{ .a = a, .pages = .{ .a = a } };
    defer heap.deinit();
    for (0..100) |i| try heap.mark(try heap.cell(V.int(i)));
    try heap.sweep();
    heap.minors_since_major = Heap.usual_minors;
    try std.testing.expect(heap.canCollectYoung());
    heap.minors_since_major = 24;
    try std.testing.expect(!heap.canCollectYoung());
    heap.minors_since_major = 23;
    try std.testing.expect(heap.canCollectYoung());
    heap.target_interval = 100;
    try std.testing.expect(!heap.canCollectYoung());
    heap.target_interval = 0;
    var budget = Budget{ .parent = a, .limit = 1 << 22 };
    heap.budget = &budget;
    try std.testing.expect(!heap.canCollectYoung());
    heap.budget = null;
    // Promoting a quarter of the live set calls for a full trace.
    heap.promotion_limit = heap.old_count;
    try std.testing.expect(!heap.canCollectYoung());
}

test "a small heap ages its survivors until old arrays cost too much to read again" {
    const a = std.testing.allocator;
    const expect = std.testing.expect;
    var heap = Heap{ .a = a, .pages = .{ .a = a } };
    defer heap.deinit();
    for (0..100) |i| try heap.mark(try heap.cell(V.int(i)));
    try heap.sweep();
    var set = Remembered{ .allocator = a };
    defer set.deinit();
    for ([_]struct { usize, bool }{ .{ 0, true }, .{ Heap.min_nursery - 1, true }, .{ Heap.min_nursery, false }, .{ 0, true } }) |step| {
        heap.minors_since_major = 2;
        heap.rescanned_items = step[0];
        try heap.beginCollection(&set, true, false);
        try expect(heap.age_survivors == step[1] and heap.rescanned_items == 0);
    }
    heap.target_interval = 100;
    try heap.beginCollection(&set, true, false);
    try expect(!heap.age_survivors);
}

test "high nursery survival combines intervals within the normal major limit" {
    const a = std.testing.allocator;
    const expect = std.testing.expect;
    const first = Heap.max_nursery * Heap.usual_minors;
    const end = first + Heap.max_nursery;
    const normal = end + Heap.max_nursery;
    // The scheduling decision only uses counters after a completed sweep.
    var heap = Heap{
        .a = a,
        .pages = .{ .a = a },
        .live = end,
        .minors_since_major = 1,
        .major_limit = first * 3,
    };
    heap.scheduleCollection(0);
    heap.adjustForSurvival(first, Heap.max_nursery / 4);
    try expect(heap.threshold == normal);
    heap.adjustForSurvival(first + Heap.max_nursery / 2, 0);
    try expect(heap.threshold == normal);
    heap.external_in_minors = Heap.external_limit;
    heap.adjustForSurvival(first, 0);
    try expect(heap.threshold == normal);
    heap.external_in_minors = 0;
    var budget = Budget{ .parent = a, .limit = 1 << 30 };
    heap.budget = &budget;
    heap.adjustForSurvival(first, 0);
    try expect(heap.threshold == normal);
    heap.budget = null;
    heap.target_interval = 17;
    heap.scheduleCollection(0);
    heap.adjustForSurvival(first, 0);
    try expect(heap.threshold == end + 17);
    heap.target_interval = 0;
    heap.adjustForSurvival(first, 0);
    try expect(heap.threshold == 2 * first and heap.major_limit == heap.threshold);
    heap.scheduleCollection(0);
    heap.minors_since_major = 3;
    heap.adjustForSurvival(first, 0);
    try expect(heap.threshold == first + 6 * Heap.max_nursery);
    heap.scheduleCollection(0);
    heap.major_limit = normal + 1;
    heap.adjustForSurvival(first, 0);
    try expect(heap.threshold == normal + 1);
    heap.scheduleCollection(42);
    try expect(heap.threshold == end + 42);
    // Count reclaimed young objects when budgeting the combined interval.
    const dead = Heap.max_nursery / 16;
    heap.live = end - dead;
    heap.minors_since_major = 1;
    heap.major_limit = first * 3;
    heap.scheduleCollection(0);
    heap.adjustForSurvival(first, dead);
    try expect(heap.threshold < 2 * first);
    try expect(heap.threshold >= first + Heap.usual_minors * (Heap.max_nursery - dead));
    try expect(heap.threshold == heap.major_limit);
}

test "reverse sweep keeps survivor order across page boundaries and index shrink" {
    var heap = Heap{ .a = std.testing.allocator, .pages = .{ .a = std.testing.allocator } };
    defer heap.deinit();
    var kept: [10]V = undefined;
    for (0..50000) |i| {
        const v = try heap.cell(V.int(i));
        if (i % 5000 == 0) kept[i / 5000] = v;
    }
    try heap.markAll(&kept);
    try heap.sweep();
    try std.testing.expectEqual(kept.len, heap.live);
    for (kept, 0..) |v, i| {
        const c = v.ptr(val.Cell);
        try std.testing.expectEqual(&c.header, heap.members[i]);
        try std.testing.expectEqual(@as(f64, @floatFromInt(i * 5000)), c.value.asNum());
    }
    for (0..1000) |_| _ = try heap.plain(V.nil, .ordinary);
    try heap.sweep();
    try std.testing.expectEqual(0, heap.live);
    try std.testing.expectEqual(51000, heap.freed);
}

test "tracing lookahead drains delayed edges, cycles and short tails" {
    const a = std.testing.allocator;
    var heap = Heap{ .a = a, .pages = .{ .a = a }, .shapes_table = try shapes.Table.init(a) };
    defer heap.deinit();
    const root = try heap.plain(V.nil, .ordinary);
    var parent = root;
    const count = 43;
    for (0..count) |i| {
        const child = try heap.plain(V.nil, .ordinary);
        const o = Object.from(parent);
        try o.put(a, "left", .{ .value = child });
        try o.put(a, "right", .{ .value = root });
        try o.put(a, "index", .{ .value = V.int(i) });
        _ = try heap.plain(V.nil, .ordinary);
        parent = child;
    }
    // Repeat the same edge in many fields. The chain also tests
    // partially filled batches and cycles through the root.
    for (0..37) |i| {
        var key: [16]u8 = undefined;
        const name = try std.fmt.bufPrint(&key, "also{d}", .{i});
        try Object.from(root).put(a, name, .{ .value = parent });
    }
    const leaf = try heap.string("leaf", false);
    try Object.from(parent).put(a, "value", .{ .value = leaf });
    try heap.mark(root);
    var q = Heap.Lookahead{};
    try heap.drainWork(&q);
    try std.testing.expect(!q.pending());
    try std.testing.expect(heap.liveHeader(leaf.ptr(Header)));
    try std.testing.expectEqual(0, heap.gray.items.len);
    try heap.sweep();
    try std.testing.expectEqual(count + 2, heap.live);
    try heap.sweep();
    try std.testing.expectEqual(0, heap.live);
}

test "both tracing queues survive a retry after mark stack growth fails" {
    var fail = std.testing.FailingAllocator.init(std.testing.allocator, .{});
    const a = fail.allocator();
    var heap = Heap{ .a = a, .pages = .{ .a = a } };
    defer heap.deinit();
    var set = Remembered{ .allocator = a };
    defer set.deinit();
    var q = Heap.Lookahead{};
    var roots: [q.objects.entries.len + 5]V = undefined;
    var cells: [roots.len]V = undefined;
    for (&roots, &cells, 0..) |*root, *cell, i| {
        root.* = try heap.plain(V.nil, .ordinary);
        var name: [32]u8 = undefined;
        const key = try std.fmt.bufPrint(&name, "\xff{d}:key", .{i});
        cell.* = try heap.cell(try heap.string(key, true));
    }
    _ = try heap.plain(V.nil, .ordinary);

    // Fill both queues, then fail after a few visits have been committed.
    try heap.gray.ensureTotalCapacityPrecise(a, 2);
    for (roots[0..q.objects.entries.len], cells[0..q.others.entries.len]) |object, cell| {
        try q.push(&heap, object);
        try q.push(&heap, cell);
    }
    fail.fail_index = fail.alloc_index;
    fail.resize_fail_index = fail.resize_index;
    try std.testing.expectError(error.OutOfMemory, q.flush(&heap));
    try std.testing.expect(heap.gray.items.len > 0);
    try std.testing.expect(!roots[heap.gray.items.len].ptr(Header).marked);
    heap.abortMark(&set);
    fail.fail_index = std.math.maxInt(usize);
    fail.resize_fail_index = std.math.maxInt(usize);

    // Retry from the roots, including the final partial batches. Cells
    // require another visit to keep their symbol values alive.
    q = .{};
    for (roots, cells) |object, cell| {
        try q.push(&heap, object);
        try q.push(&heap, cell);
    }
    try heap.drainWork(&q);
    try std.testing.expect(!q.pending());
    try heap.sweep();
    try std.testing.expectEqual(3 * roots.len, heap.live);
    try heap.sweep();
    try std.testing.expectEqual(0, heap.live);
}

test "colliding short strings compare overlapping words and the middle of longer keys" {
    var h = Heap{ .a = std.testing.allocator, .pages = .{ .a = std.testing.allocator } };
    defer h.deinit();
    const pairs = [_][2]Name{
        .{ "0066", "0092" },
        .{ "0047a", "0088a" },
        .{ "0059aa", "0101aa" },
        .{ "0022aaa", "0109aaa" },
        .{ "0071aaaa", "0100aaaa" },
        .{ "aaaa0058", "aaaa0087" },
        .{ "abcdXefgh", "abcdYefgh" },
    };
    for (pairs) |pair| {
        try std.testing.expectEqual(Heap.shortKey(pair[0]), Heap.shortKey(pair[1]));
        const first = try h.string(pair[0], false);
        const second = try h.string(pair[1], false);
        try std.testing.expectEqualStrings(pair[0], first.bytes());
        try std.testing.expectEqualStrings(pair[1], second.bytes());
        try std.testing.expect(second.is(try h.string(pair[1], false)));
    }
}

test "inline integer joins check the full key and reuse only the correct operand order" {
    var h = Heap{ .a = std.testing.allocator, .pages = .{ .a = std.testing.allocator } };
    defer h.deinit();
    const a = try h.string("a\xc3\xa9", false);
    const b = try h.string("aYZ", false);
    const first = try h.joinInteger(a, a.ptr(val.String), -57, "-57");
    try std.testing.expect(first.is(try h.joinInteger(a, a.ptr(val.String), -57, "-57")));
    const other = try h.joinInteger(b, b.ptr(val.String), -57, "-57");
    const reversed = try h.joinInteger(V.int(-57), b.ptr(val.String), -57, "-57");
    try std.testing.expectEqualStrings("a\xc3\xa9-57", first.bytes());
    try std.testing.expectEqual(5, first.ptr(val.String).length);
    try std.testing.expectEqualStrings("aYZ-57", other.bytes());
    try std.testing.expectEqualStrings("-57aYZ", reversed.bytes());
}

test "decimal index strings keep their own digits across format boundaries" {
    var h = Heap{ .a = std.testing.allocator, .pages = .{ .a = std.testing.allocator } };
    defer h.deinit();
    const indices = [_]usize{ 0, 9, 10, 99, 100, 999, 1000, 32767, 32768, std.math.maxInt(u32), std.math.maxInt(usize) };
    var strings: [indices.len]V = undefined;
    for (&strings, indices) |*s, i| s.* = try h.decimalString(i);
    for (strings, indices) |s, i| {
        var buffer: [20]u8 = undefined;
        const digits = try std.fmt.bufPrint(&buffer, "{d}", .{i});
        try std.testing.expectEqualStrings(digits, s.bytes());
        try std.testing.expectEqual(digits.len, s.ptr(val.String).length);
    }
}

test "consecutive string slots cover every key cache set in both build modes" {
    inline for (.{ KeySlot, DictionarySlot }) |Slot| {
        const sets = if (Slot == KeySlot) KeySlot.sets else Slot.count;
        var seen: [sets]bool = @splat(false);
        for (0..sets) |i| {
            const offset = @sizeOf(val.String) * i;
            const bucket = if (Slot == KeySlot) KeySlot.index(.{ .bits = offset }) else (offset >> key_shift) & (sets - 1);
            try std.testing.expect(!seen[bucket]);
            seen[bucket] = true;
        }
    }
}

test "stable old graphs defer full traces within promotion, byte and cycle bounds" {
    const a = std.testing.allocator;
    const expect = std.testing.expect;
    var heap = Heap{
        .a = a,
        .pages = .{ .a = a },
        .live = 1 << 20,
        .old_count = 1 << 20,
        .promotion_limit = (1 << 20) + 32768,
        .major_limit = 2 << 20,
        .minors_since_major = 63,
        .external_in_minors = (16 << 20) - 1,
    };
    try expect(heap.canCollectYoung());
    heap.external_since_gc = 1;
    try expect(!heap.canCollectYoung());
    heap.external_since_gc = 0;
    heap.minors_since_major = 64;
    try expect(!heap.canCollectYoung());
    heap.old_count = 16 << 20;
    heap.live = heap.old_count;
    heap.major_limit = heap.live * 2;
    heap.promotion_limit = heap.live + 32768;
    heap.minors_since_major = 191;
    try expect(heap.canCollectYoung());
    heap.minors_since_major = 192;
    try expect(!heap.canCollectYoung());
    heap.minors_since_major = 25;
    heap.external_in_minors = 64 << 20;
    try expect(!heap.canCollectYoung());
    heap.external_in_minors = 0;
    heap.old_count = heap.promotion_limit;
    heap.live = heap.old_count;
    try expect(!heap.canCollectYoung());
}
