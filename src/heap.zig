//! Non-moving, tracing heap. Values embedded in native code are immutable
//! literals owned by the program. All other references must be reachable
//! through the VM roots at a safepoint.
const std = @import("std");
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
        .buffer, .view, .async_array, .function, .native, .iterator, .helper, .generator, .regexp, .intl, .wasm_global, .wasm_table, .wasm_memory, .wasm_tag, .wasm_exception, .wasm_aggregate => true,
        else => false,
    };
}
const ArrayStorage = extern union {
    local: [shapes.inline_count]V,
    owner: *bc.Program,
};
const Storage = storage: {
    const info = @typeInfo(Data).@"union";
    var fields: [info.field_names.len]type = undefined;
    for (info.field_names, info.field_types, &fields) |name, T, *field| {
        const kind = @field(DataKind, name);
        field.* = if (kind == .ordinary) [shapes.inline_count]V else if (kind == .array) ArrayStorage else if (extended(kind)) *T else T;
    }
    break :storage @Union(.auto, DataKind, info.field_names, &fields, &@splat(.{}));
};
const Extended = struct { object: Object, extra: Data };

/// Native callbacks have no lexical environment. Keep their two default
/// properties with the callback, including on short-lived promise handlers.
const NativeRecord = struct {
    object: Object,
    native: Native,
    initial: Properties.Store,
    fields: [2]V,
};

/// A closure and its initial properties live for the same lifetime. Most
/// closures never change them, so keep one word for the length, name and
/// prototype, and attribute bytes in the store. The names are constants.
/// A later structural edit migrates to a normal dictionary of descriptors.
const FunctionRecord = struct {
    object: Object,
    closure: Closure,
    initial: Properties.Store,
    fields: [3]V,
    local: [4]V,

    fn from(obj: *Object) *FunctionRecord {
        std.debug.assert(obj.data == .function);
        return @fieldParentPtr("object", obj);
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

    /// The initial data properties of a closure or native function.
    pub const Callable = struct {
        names: [*]const Name,
        fields: [*]V,
        attributes: [5]Descriptor.Attributes,
        count: u8,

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
                .metadata = .{ .changed = bits.changed },
            };
        }

        fn replace(record: *Callable, i: usize, desc: Descriptor) bool {
            const bits = desc.attributes() orelse return false;
            const place = record.slot(i);
            if (place == &restricted) {
                if (!desc.value.is(V.nil) or desc.writable or desc.configurable) return false;
            } else place.* = desc.value;
            record.attributes[i] = bits;
            return true;
        }

        fn live(record: *const Callable) []const V {
            return record.fields[0..@min(record.count, 3)];
        }
    };

    const Store = union(enum) {
        single: struct { record: *Single, owned: bool },
        function: Callable,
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
                .described => |record| record.keys.names,
                .record => |record| record.names,
                .compact => |record| record.items(.key),
                .map => |*map| map.keys(),
            };
        }
        /// Callables have no descriptors in memory. Use Properties.at.
        pub fn values(s: *Store) []Descriptor {
            return switch (s.*) {
                .single => |one| @as(*[1]Descriptor, @ptrCast(&one.record.desc)),
                .function => unreachable,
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
                .map => |*map| map.getIndex(name),
            };
        }
        fn getPtr(s: *Store, name: Name) ?*Descriptor {
            return switch (s.*) {
                .single => |one| if (std.mem.eql(u8, one.record.names[0], name)) &one.record.desc else null,
                .function => null,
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
        if (p.callable()) |record| return record.at(p.getIndex(name) orelse return null);
        const d = p.descriptorPtr(name) orelse return null;
        return d.*;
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
        if (p.callable()) |record| return record.at(i);
        return p.storage.dict.?.values()[i];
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
            return if (write and !record.attributes[i].writable) null else record.slot(i);
        }
        const d = p.descriptorPtr(name) orelse return null;
        return if (d.accessor or (write and !d.writable)) null else &d.value;
    }

    fn addSlot(p: *Properties, a: Allocator, next: *shapes.Layout, value: V) !void {
        const layout = p.layout.?;
        const i = layout.names.len;
        if (i == layout.capacity()) {
            const expanded = try a.alloc(V, next.capacity());
            if (i != 0) {
                @memcpy(expanded[0..i], p.storage.slots[0..i]);
                if (layout.external or i > shapes.inline_count) a.free(p.storage.slots[0..i]);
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

    fn freeDict(store: *Store, a: Allocator) void {
        switch (store.*) {
            .single => |one| {
                if (one.owned) a.destroy(one.record);
                return;
            },
            .function => return,
            .described => |record| a.free(record.fields),
            .record => |record| {
                const start: [*]align(@alignOf(Store)) u8 = @ptrCast(store);
                a.free(start[0..recordBytes(record.names.len)]);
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
            if (layout.names.len > shapes.inline_count or (layout.external and layout.names.len != 0))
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

    fn record(set: *Remembered, obj: *Object) void {
        if (set.overflow) return;
        set.owners.append(set.allocator, obj) catch {
            set.overflow = true;
        };
    }

    pub fn deinit(set: *Remembered) void {
        set.owners.deinit(set.allocator);
    }
};

pub const Object = struct {
    header: Header = .{ .kind = .object },
    realm: ?*@import("vm.zig").Realm = null,
    proto: V,
    // Old objects with untracked internal state stay in the scan list.
    // Old plain records and arrays join on the first write.
    clean: bool = false,
    html_dda: bool = false,
    /// Loadable by native call guards without inspecting the tagged union.
    function_code: ?*bc.Code = null,
    direct_kind: bc.Indexed = .dense,
    shape: u32 = shapes.dictionary,
    /// Dense array storage, bound arguments, class field definitions, or
    /// collection entries. A missing array element is V.empty, never undefined.
    items: std.ArrayList(V) = .empty,
    props: Properties = .{},
    // Keep the shape guard and the in-object values it protects together.
    data: Storage,
    extensible: bool = true,
    // Keep flags read directly by generated code in separate bytes.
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
        reserved: u3 = 0,
    } = .{},
    /// Native element stores must enter the runtime for frozen or shared arrays.
    store_barrier: bool = false,
    elements: Elements = .dynamic,
    /// Logical array length, or the initial indexed range of an arguments object.
    length: u32 = 0,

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
        self.array_flags.initial_dense = self.length <= (1 << 25);
    }

    pub fn inheritElements(self: *Object, source: *const Object) void {
        const kind = source.elementProfile();
        if (kind != .dictionary and @backingInt(kind) > @backingInt(self.array_flags.profile)) self.array_flags.profile = kind;
        if (source.array_flags.had_holes or source.items.items.len < source.length) self.array_flags.had_holes = true;
    }

    pub fn elementProfile(self: *const Object) ElementProfile {
        std.debug.assert(self.data == .array);
        return self.array_flags.profile.observe(self.items.items);
    }

    /// Zig does not expose tagged union payload offsets via @offsetOf.
    /// Query an actual tagged object in the compiler process.
    pub fn payloadOffset(comptime kind: DataKind) u32 {
        var o = Object{ .proto = V.nil, .data = @unionInit(Storage, @tagName(kind), undefined) };
        return @intCast(@intFromPtr(&@field(o.data, @tagName(kind))) - @intFromPtr(&o));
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
            self.direct_kind = kind;
        }
    }

    // Some stores (including native helpers) have the receiver and the
    // embedding allocator, without a VM. Always use its owning heap for
    // property and element storage, including after a realm change.
    fn storageAllocator(self: *const Object, fallback: Allocator) Allocator {
        if (self.realm) |r| if (r.budget) |b| return b.allocator();
        return fallback;
    }

    fn trackable(self: *Object) bool {
        if (self.realm == null or self.realm.?.bindings().is(self.valueOf()) or self.realm.?.global.is(self.valueOf())) return false;
        // Property and prototype barriers cover both compact and
        // dictionary objects. A function's captures are immutable cell
        // references. Home objects and class fields have their own barriers.
        return switch (self.data) {
            .array, .boxed, .view, .date, .bound, .function => true,
            .native, .ordinary => self.items.items.len == 0,
            else => false,
        };
    }

    pub fn setHome(self: *Object, home: V) void {
        self.remember();
        self.data.function.home = home;
    }

    pub fn addField(self: *Object, parent: Allocator, key: V, value: V, flags: bc.Index) !void {
        const a = self.storageAllocator(parent);
        self.remember();
        try self.items.appendSlice(a, &.{ key, value, V.int(flags) });
    }

    inline fn resetRevision(self: *Object) void {
        if (self.array_flags.watched) {
            @import("jit_watch.zig").invalidate(self.realm.?, self.header.revision);
            self.array_flags.watched = false;
        }
        self.header.revision = 0;
    }

    fn installCallable(self: *Object, record: anytype, length: u32, name: V, names: []const Name, writable: bool) void {
        std.debug.assert(self.props.layout == null and self.props.storage.dict == null);
        std.debug.assert(names.len >= 2 and names.len <= 5);
        record.fields[0] = V.int(length);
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
        const bytes = try a.alignedAlloc(u8, .of(Properties.Store), Properties.recordBytes(names.len));
        const store: *Properties.Store = @ptrCast(bytes.ptr);
        const fields: [*]Descriptor = @ptrCast(@alignCast(bytes.ptr + Properties.record_fields));
        store.* = .{ .record = .{ .names = names, .fields = fields } };
        self.props.deinit(a);
        self.props = .{ .storage = .{ .dict = store } };
        self.shape = shapes.dictionary;
        return fields[0..names.len];
    }

    /// The unmapped element of an arguments object that still has its
    /// original properties. Element i has the i-th name.
    pub fn argument(self: *const Object, i: usize) ?V {
        if (self.data != .arguments or self.items.items.len != 0 or self.props.layout != null) return null;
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

    pub fn initNativeProperties(self: *Object, name: V, length: u32) void {
        std.debug.assert(self.data == .native);
        const record: *NativeRecord = @fieldParentPtr("object", self);
        self.installCallable(record, length, name, &.{ "length", "name" }, false);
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
        self.installCallable(record, code.length, name, names, constructor and (code.kind == .function or code.generator));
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
        if (!self.clean) return;
        self.clean = false;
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
        const store = try a.create(Properties.Store);
        errdefer a.destroy(store);
        const fields = try a.alloc(Descriptor, layout.names.len);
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
    pub fn transition(self: *Object, parent: Allocator, next: *shapes.Layout, value: V) !void {
        const a = self.storageAllocator(parent);
        self.remember();
        self.resetRevision();
        const selected = if (self.data == .ordinary) next.append(self.props.layout.?, value) else next;
        try self.props.addSlot(a, selected, value);
        if (self.shape != shapes.array) self.shape = selected.id;
    }

    pub fn put(self: *Object, parent: Allocator, name: Name, desc: Descriptor) !void {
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
            if (store.* == .compact) if (store.getPtr(name)) |slot| {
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
        const slots = if (n <= shapes.inline_count) self.props.storage.slots else (try a.alloc(V, layout.capacity())).ptr;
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
        if (!self.proto.is(other.proto) or self.realm != other.realm or self.extensible != other.extensible or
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
            .arguments => if ((self.items.items.len == 0) != (other.items.items.len == 0)) return false,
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
        if (self.data == .arguments) return (left.present < self.length) == (right.present < other.length);
        return left.sparse() == right.sparse();
    }

    fn hasAccessors(self: *const Object) bool {
        if (self.props.layout != null) return false;
        const store = self.props.storage.dict orelse return false;
        if (store.* == .function) return false;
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
                            ((d.writable and d.configurable) or (!obj.extensible and !d.configurable)))
                        {
                            cursor.used += 1;
                            cursor.limit = @max(cursor.limit, @as(usize, element) + 1);
                            if (element < obj.length) cursor.present += 1;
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
            if (origin == .literal and layout.table.inspect_fields and !site.sparse_indices and layout == &layout.table.root) {
                const start = layout.table.literalRoot(site.names.len);
                self.props.layout = start;
                self.shape = start.id;
            }
        }
        for (site.names, values) |name, value| try self.put(a, name, .{ .value = value });
        site.layout = self.props.layout;
    }

    fn fromProgram(self: *const Object) bool {
        return self.elements == .constants or self.elements == .numeric_constants;
    }

    /// Use the payload area of short arrays for mutable elements. Longer
    /// constant literals can borrow read-only slots in their source unit.
    pub fn initElements(self: *Object, heap: *Heap, values: []const V, reserve: usize, owner: ?*bc.Program) !void {
        const n = @max(reserve, values.len);
        if (n <= shapes.inline_count) {
            self.data.array = .{ .local = undefined };
            self.items = .initBuffer(&self.data.array.local);
            self.items.appendSliceAssumeCapacity(values);
            self.elements = .embedded;
        } else if (owner != null and n == values.len) {
            self.items = .fromOwnedSlice(@constCast(values));
            self.elements = .constants;
            self.data.array = .{ .owner = owner.? };
            self.store_barrier = true;
        } else {
            try self.items.ensureTotalCapacityPrecise(heap.payloadAllocator(), n);
            heap.external_since_gc +|= self.items.capacity * @sizeOf(V);
            self.items.appendSliceAssumeCapacity(values);
        }
        self.length = @intCast(values.len);
    }

    pub fn ensureItems(self: *Object, heap: *Heap, needed: usize) !void {
        const before = self.items.capacity;
        if (needed <= before) return;
        try self.items.ensureTotalCapacity(heap.payloadAllocator(), needed);
        heap.external_since_gc +|= (self.items.capacity - before) * @sizeOf(V);
    }

    pub fn writableElements(self: *Object, heap: *Heap, needed: usize) !void {
        if (self.array_flags.intrinsic_prototype and needed > 0) self.realm.?.protectors.?.no_elements = false;
        // Adding the first element to a prototype can change every
        // inherited hole, even without a named property transition.
        if (self.array_flags.watched) self.resetRevision();
        self.remember();
        if (self.elements == .dynamic) return self.ensureItems(heap, needed);
        if (self.elements == .numeric_inline) {
            self.elements = .embedded;
            self.store_barrier = self.array_flags.frozen;
        }
        if (self.elements == .embedded and needed <= shapes.inline_count) return;
        const n = @max(needed, self.items.items.len);
        var copy: std.ArrayList(V) = .empty;
        try copy.ensureTotalCapacityPrecise(heap.payloadAllocator(), @max(8, n));
        heap.external_since_gc +|= copy.capacity * @sizeOf(V);
        copy.appendSliceAssumeCapacity(self.items.items);
        self.items = copy;
        self.elements = .dynamic;
        self.store_barrier = self.array_flags.frozen;
    }

    /// Small gaps can use the contiguous buffer. Larger gaps use named
    /// slots so a single far-away store does not materialize every hole.
    /// Keep the interpreter and optimized insertion threshold identical.
    pub fn denseIndex(self: *const Object, index: u32) bool {
        if (self.array_flags.profile == .dictionary) return false;
        if (self.array_flags.initial_dense and index < self.length and self.length <= (1 << 25)) return true;
        const len = self.items.items.len;
        return index < len + 1024 or (index < self.length and index <= len + 4096);
    }

    pub fn append(self: *Object, heap: *Heap, value: V) !void {
        try self.writableElements(heap, self.items.items.len + 1);
        self.items.appendAssumeCapacity(value);
        self.length = @max(self.length, @as(u32, @intCast(self.items.items.len)));
    }

    pub fn collection(self: *Object) *Collection {
        return switch (self.data) {
            .map, .set, .weak_set, .weak_map => |*table| table,
            else => unreachable,
        };
    }

    fn deinit(self: *Object, heap: *Heap) void {
        const a = heap.payloadAllocator();
        self.props.deinit(a);
        if (self.elements == .dynamic) self.items.deinit(a);
        switch (self.data) {
            .wasm_module => |m| m.deinit(),
            .wasm_instance => |s| s.deinit(),
            .wasm_continuation => |c| c.deinit(heap),
            .wasm_tag => |t| t.deinit(a),
            .wasm_aggregate => |o| a.free(o.fields),
            .wasm_exception => |e| a.free(e.values),
            .function => |f| if (f.captures.len != 0 and f.captures.ptr != @as([*]V, &FunctionRecord.from(self).local)) a.free(f.captures),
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
    // The survivors of an explicit nursery collection stay in allocation
    // order between old_count and survivor_end. No per-object age byte.
    survivor_end: usize = 0,
    age_survivors: bool = false,
    old_cells: ?*val.Cell = null,
    minor: bool = false,
    minor_collections: u64 = 0,
    minors_since_major: u8 = 0,
    major_limit: usize = 0,
    promoted: u64 = 0,
    rescanned: u64 = 0,
    pages: @import("pool.zig").Pages,
    objects: Pool(Object) = .{},
    extended_objects: Pool(Extended) = .{},
    functions: Pool(FunctionRecord) = .{},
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
    threshold: usize = 4096,
    target_interval: usize = 0,
    external_since_gc: usize = 0,
    collections: u64 = 0,
    freed: u64 = 0,

    pub fn setBudget(self: *Heap, b: *Budget) void {
        std.debug.assert(self.live == 0);
        self.budget = b;
        inline for (.{ "objects", "extended_objects", "functions", "natives", "strings", "cells", "bigints" }) |name| {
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
            self.live -= 1;
            self.destroy(self.members[self.live]);
        }
        std.debug.assert(self.shared_blocks.count() == 0);
        self.shared_blocks.deinit(self.a);
        self.a.free(self.members);
        self.objects.deinit(&self.pages);
        self.extended_objects.deinit(&self.pages);
        self.functions.deinit(&self.pages);
        self.natives.deinit(&self.pages);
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

    inline fn reserve(self: *Heap, n: usize) !void {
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

    /// A record or array has no variable-size payload at allocation
    /// time. Its body can immediately hold fields or mutable elements.
    pub inline fn plain(self: *Heap, proto: V, comptime kind: DataKind) !V {
        comptime std.debug.assert(kind == .ordinary or kind == .array);
        try self.reserve(1);
        const o = try self.objects.create(&self.pages);
        o.* = .{ .proto = proto, .data = @unionInit(Storage, @tagName(kind), undefined), .realm = self.realm };
        if (kind == .array) o.shape = shapes.array;
        if (self.shapes_table) |table| {
            if (kind == .array) {
                o.props.layout = &table.array_root;
                o.props.storage = .{ .slots = @ptrCast(&o.data) };
            } else {
                o.shape = shapes.initial;
                o.props.layout = &table.root;
                o.props.storage = .{ .slots = &o.data.ordinary };
            }
        }
        self.publish(&o.header);
        return o.valueOf();
    }

    /// Install a cached short layout and its inline slots as one record.
    /// Recheck field feedback on every instance. The site owns the key
    /// sequence and the table owns all versions of the same layout.
    pub inline fn createRecord(self: *Heap, proto: V, site: *bc.Literal, values: []const V, comptime origin: Object.FieldOrigin, numbers: u8) !V {
        if (site.layout) |cached| if (shapes.inlineSlots(cached.id)) {
            std.debug.assert(cached.names.len == values.len and values.len <= shapes.inline_count);
            try self.reserve(1);
            const o = try self.objects.create(&self.pages);
            const layout = cached.observeInline(values, numbers);
            o.* = .{
                .proto = proto,
                .data = .{ .ordinary = undefined },
                .realm = self.realm,
                .props = .{ .layout = layout },
                .shape = layout.id,
                .array_flags = .{ .sparse_indices = site.sparse_indices },
            };
            o.props.storage = .{ .slots = &o.data.ordinary };
            inline for (0..shapes.inline_count) |i| {
                if (i < values.len) o.data.ordinary[i] = values[i];
            }
            self.publish(&o.header);
            site.layout = layout;
            return o.valueOf();
        };
        const instance = try self.plain(proto, .ordinary);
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
        var index: usize = 0;
        try self.reserve(out.len);
        while (index < out.len) {
            const block = try self.objects.createBatch(&self.pages, out.len - index);
            for (block, self.live..) |*o, slot| {
                o.* = .{
                    .header = .{ .kind = .object },
                    .proto = proto,
                    .data = .{ .ordinary = undefined },
                    .realm = self.realm,
                    .props = .{ .layout = layout },
                    .shape = layout.id,
                    .array_flags = .{ .sparse_indices = site.sparse_indices },
                };
                o.props.storage = .{ .slots = &o.data.ordinary };
                inline for (0..shapes.inline_count) |k| {
                    if (k < width) o.data.ordinary[k] = columns[k * stride + index];
                }
                self.members[slot] = &o.header;
                out[index] = o.valueOf();
                index += 1;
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
        record.closure = closure;
        if (count) |n| {
            std.debug.assert(closure.captures.len == 0);
            record.closure.captures = if (n <= record.local.len) record.local[0..n] else try self.payloadAllocator().alloc(V, n);
        }
        record.object = .{
            .proto = proto,
            .data = .{ .function = &record.closure },
            .realm = self.realm,
            .function_code = closure.code,
        };
        self.publish(&record.object.header);
        return record.object.valueOf();
    }

    /// Native functions use a fixed record with the callable's own
    /// descriptors. Publish the bare object before allocating the name
    /// so allocation failure leaves a complete, collectible object.
    pub fn nativeFunction(self: *Heap, proto: V, payload: Native, length: ?u32) !V {
        try self.reserve(1);
        const record = try self.natives.create(&self.pages);
        record.native = payload;
        record.object = .{ .proto = proto, .data = .{ .native = &record.native }, .realm = self.realm };
        self.publish(&record.object.header);
        if (length) |len| record.object.initNativeProperties(try self.string(payload.name, false), len);
        return record.object.valueOf();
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
            inline else => |payload, kind| blk: {
                try self.reserve(1);
                if (comptime extended(kind)) {
                    const allocation = try self.extended_objects.create(&self.pages);
                    allocation.extra = data;
                    break :blk .{ &allocation.object, @unionInit(Storage, @tagName(kind), &@field(allocation.extra, @tagName(kind))) };
                }
                break :blk .{ try self.objects.create(&self.pages), @unionInit(Storage, @tagName(kind), payload) };
            },
        };
        o.* = .{ .proto = proto, .data = storage, .realm = self.realm };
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
            o.props.storage = .{ .slots = @ptrCast(&o.data) };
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

    pub fn string(self: *Heap, bytes: Name, comptime symbol: bool) !V {
        const bucket = if (!symbol and bytes.len <= 24) &self.small_strings[shortKey(bytes)] else null;
        if (bucket) |entry| if (entry.*) |hit| {
            if (std.mem.eql(u8, bytes, hit.data)) return V.ref(.string, hit);
        };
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

    /// Produce a flat string directly in its final storage. The producer
    /// cannot run JS or trigger GC before the string has been published.
    pub fn fillString(self: *Heap, bytes: usize, ascii: bool, producer: anytype) !V {
        try self.reserve(1);
        const s = try self.strings.create(&self.pages);
        errdefer self.strings.destroy(&self.pages, s);
        const data = try s.allocate(self.payloadAllocator(), bytes, false);
        errdefer s.deinit(self.payloadAllocator());
        producer.fill(data);
        if (ascii) s.length = bytes else try s.index(self.payloadAllocator());
        if (!s.isInline()) self.external_since_gc +|= bytes;
        self.publish(&s.header);
        return V.ref(.string, s);
    }

    pub fn concatenate(self: *Heap, left: V, prefix: Name, suffix: Name) !V {
        if (left.isString() and suffix.len == 0) return left;
        if (prefix.len + suffix.len <= 24) {
            var data: [24]u8 = undefined;
            @memcpy(data[0..prefix.len], prefix);
            @memcpy(data[prefix.len..][0..suffix.len], suffix);
            return self.string(data[0 .. prefix.len + suffix.len], false);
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
            self.external_since_gc +|= try s.append(self.payloadAllocator(), left.ptr(val.String), suffix);
        } else {
            const data = try s.allocate(self.payloadAllocator(), size, false);
            errdefer s.deinit(self.payloadAllocator());
            @memcpy(data[0..prefix.len], prefix);
            @memcpy(data[prefix.len..], suffix);
            if (!s.isInline()) self.external_since_gc +|= size;
            try s.index(self.payloadAllocator());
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
                } else if (o.data == .native) {
                    self.natives.destroy(&self.pages, @fieldParentPtr("object", o));
                } else if (extended(o.data)) {
                    const allocation: *Extended = @fieldParentPtr("object", o);
                    self.extended_objects.destroy(&self.pages, allocation);
                } else self.objects.destroy(&self.pages, o);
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
                for (cache.entries) |entry| {
                    if (entry.shape == 0) break;
                    try self.mark(.{ .bits = entry.key });
                }
                // A symbol is held by its live dictionary descriptor. Never
                // follow weak key bits left by a dead holder after a minor GC.
                const key = V{ .bits = cache.prototype.key };
                if (cache.prototype.revision != 0 and key.isString()) try self.mark(key);
                if (cache.guarded_key.isString()) try self.mark(cache.guarded_key);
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
        if (@import("builtin").mode == .debug or (h.kind != .string and h.kind != .bigint)) {
            if (self.gray.items.len == self.gray.capacity) try self.gray.ensureUnusedCapacity(self.a, 1);
            self.gray.appendAssumeCapacity(h);
        }
        h.marked = true;
    }

    pub fn mark(self: *Heap, v: V) !void {
        return self.markValue(v);
    }

    pub fn markAll(self: *Heap, values: []const V) !void {
        for (values) |value| try self.markValue(value);
    }

    /// Keep a short queue of references in flight during full collections.
    /// Child nodes of large graphs may be spread over many cold pages.
    /// Issue the loads ahead of testing their marks. Only references in
    /// ordinary data slots wait here, and all are resolved before processing
    /// weak keys or returning from drain.
    const Lookahead = struct {
        values: [16]V = undefined,
        cursor: u4 = 0,
        full: bool = false,

        fn pending(q: *const Lookahead) bool {
            return q.full or q.cursor != 0;
        }

        inline fn push(q: *Lookahead, heap: *Heap, v: V) !void {
            if (v.bits < @as(u64, @backingInt(val.Tag.string)) << 48) return;
            @prefetch(v.ptr(Header), .{ .locality = 1 });
            if (v.isObject()) {
                @prefetch(&v.ptr(Object).props, .{ .locality = 1 });
                @prefetch(&v.ptr(Object).elements, .{ .locality = 1 });
            }
            if (q.full) try heap.markValue(q.values[q.cursor]);
            q.values[q.cursor] = v;
            q.cursor +%= 1;
            if (q.cursor == 0) q.full = true;
        }

        fn flush(q: *Lookahead, heap: *Heap) !void {
            try heap.markAll(q.values[0..if (q.full) q.values.len else @as(usize, q.cursor)]);
            q.cursor = 0;
            q.full = false;
        }
    };

    /// Plain records and arrays are common enough to trace in the work
    /// loop. Only these two payload types have no other internal edges.
    inline fn visit(self: *Heap, h: *Header, lookahead: anytype) !void {
        if (h.kind == .object) {
            const obj: *Object = @alignCast(@fieldParentPtr("header", h));
            if (obj.props.layout) |layout| {
                if (obj.data == .ordinary or obj.data == .array) {
                    try self.markValue(obj.proto);
                    if (obj.fromProgram()) self.markProgram(obj.data.array.owner) else if (obj.items.items.len != 0) try self.markAll(obj.items.items);
                    for (obj.props.storage.slots[0..layout.names.len]) |v| {
                        if (comptime @TypeOf(lookahead) == *Lookahead) try lookahead.push(self, v) else try self.markValue(v);
                    }
                    return;
                }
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

    fn trace(self: *Heap, obj: *Object) !void {
        try self.mark(obj.proto);
        if (obj.fromProgram()) {
            self.markProgram(obj.data.array.owner);
        } else if (obj.data == .registry) {
            try self.mark(obj.data.registry.callback);
            var i: usize = 1;
            while (i < obj.items.items.len) : (i += 3) try self.mark(obj.items.items[i]);
        } else if (obj.data != .weak_map and obj.data != .weak_set) try self.markAll(obj.items.items);
        if (obj.props.layout) |layout| {
            try self.markAll(obj.props.storage.slots[0..layout.names.len]);
        } else if (obj.props.callable()) |record| {
            try self.markAll(record.live());
        } else if (obj.props.storage.dict) |dict| for (dict.values()) |p| {
            try self.mark(p.value);
            try self.mark(p.get);
            try self.mark(p.set);
            try self.mark(p.symbol);
        };
        switch (obj.data) {
            .function => |f| {
                self.markProgram(f.code.owner);
                try self.markAll(f.captures);
                try self.mark(f.lexical_this);
                try self.mark(f.lexical_target);
                try self.mark(f.super_owner);
                try self.mark(f.home);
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
            while (i < obj.items.items.len) : (i += 2) {
                const key = obj.items.items[i];
                if (key.is(V.empty)) continue;
                const live = self.liveKey(key);
                if (!prune and live) {
                    try self.mark(obj.items.items[i + 1]);
                } else if (prune and !live) {
                    const removed = obj.collection().remove(obj.items.items, key);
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
                    const cells = obj.items.items;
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

    pub fn canCollectYoung(self: *const Heap) bool {
        return self.old_count != 0 and self.minors_since_major < 8 and self.live < self.major_limit;
    }

    fn rescanOwner(self: *Heap, obj: *Object) !bool {
        std.debug.assert(obj.header.old and !obj.clean);
        self.rescanned += 1;
        try self.trace(obj);
        // Explicit minors may leave young children in the nursery.
        if (self.age_survivors or !obj.trackable()) return true;
        obj.clean = true;
        return false;
    }

    pub fn beginCollection(self: *Heap, set: *Remembered, young_only: bool, age_survivors: bool) !void {
        std.debug.assert(!age_survivors or young_only);
        self.minor = young_only;
        self.age_survivors = age_survivors;
        if (young_only) {
            // Only cells written since the last collection are listed.
            var current = self.old_cells;
            while (current) |c| : (current = c.old_next) {
                self.rescanned += 1;
                try self.mark(c.value);
            }
        }
        if (!young_only) {
            // The sweep will record only surviving owners.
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
                if (!obj.clean and try self.rescanOwner(obj)) set.record(obj);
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

    fn promote(self: *Heap, h: *Header) void {
        if (!h.old) self.promoted += 1;
        h.old = true;
        switch (h.kind) {
            .object => {
                const o: *Object = @alignCast(@fieldParentPtr("header", h));
                if (o.clean) return;
                // An object promoted on its second pass can point to
                // younger survivors. Trace it on the next pass as well.
                o.clean = !self.age_survivors and o.trackable();
                if (!o.clean and o.realm != null) o.enqueue();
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
            if (o.clean) {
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
        if (!self.validReference(obj.proto)) return false;
        if (obj.props.layout) |layout| {
            if (obj.shape != shapes.array and obj.shape != layout.id) return false;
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
        if (obj.items.items.len > obj.items.capacity) return false;
        for (obj.items.items) |v| if (!self.validReference(v)) return false;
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

    // Consecutive inline records may die together. The unvisited prefix
    // of the allocation index proves which page slots still belong to
    // this collection, including at the young generation boundary.
    const DeadRecords = struct {
        entries: []const *Header,

        fn embedded(obj: *const Object) bool {
            return obj.data == .ordinary and shapes.inlineSlots(obj.shape) and obj.items.capacity == 0;
        }

        pub fn take(run: *DeadRecords, obj: *Object) bool {
            if (run.entries.len == 0 or run.entries[run.entries.len - 1] != &obj.header) return false;
            if (obj.header.marked or !embedded(obj)) return false;
            run.entries.len -= 1;
            return true;
        }
    };

    pub fn reclaim(self: *Heap) void {
        // Only compact after successful marking. Every pointer removed here
        // will become invalid as the corresponding pool slot is recycled.
        self.retainWeakOwners(&self.weak_tables);
        self.retainWeakOwners(&self.weak_references);
        @memset(&self.small_strings, null);
        @memset(&self.key_slots, .{});
        @memset(&self.dictionary_slots, .{});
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
            if (i - first >= 16) @prefetch(self.members[i - 16], .{ .locality = 1 });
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
            if (h.kind == .object) {
                const obj: *Object = @alignCast(@fieldParentPtr("header", h));
                if (DeadRecords.embedded(obj)) {
                    var run = DeadRecords{ .entries = self.members[first..i] };
                    const n = self.objects.destroyBatch(&self.pages, obj, &run);
                    i -= n - 1;
                    continue;
                }
            }
            self.destroy(h);
        }
        const dead = write - first;
        if (dead != 0) std.mem.copyForwards(*Header, self.members[first..], self.members[write..self.live]);
        self.live -= dead;
        self.freed += dead;
        self.old_count = self.live - young;
        self.survivor_end = self.live;
        self.age_survivors = false;
        if (!self.minor and self.members.len > 4 *| @max(8192, self.live)) {
            const keep = @max(8192, self.live +| 4096);
            if (self.a.remap(self.members, keep)) |smaller| self.members = smaller;
        }
        self.external_since_gc = 0;
        self.collections += 1;
        if (self.minor) {
            self.minor_collections += 1;
            self.minors_since_major +|= 1;
        } else {
            self.major_limit = @max(self.live +| 32768, self.live *| 2);
            self.minors_since_major = 0;
            self.pages.decay();
        }
        self.minor = false;
        self.scheduleCollection(0);
    }

    /// An explicit count applies once. Later collections return to the
    /// configured allocation interval or the adaptive nursery size.
    pub fn scheduleCollection(self: *Heap, after: usize) void {
        const interval = if (self.target_interval == 0) std.math.clamp(self.live / 8, 4096, 32768) else self.target_interval;
        self.threshold = self.live +| (if (after == 0) interval else after);
    }
};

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
    // The root fans out far enough to wrap the pending queue before
    // either stack empties. The chain tests a partially filled tail.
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

test "consecutive string slots cover every key cache bucket in both build modes" {
    inline for (.{ KeySlot, DictionarySlot }) |Slot| {
        var seen: [Slot.count]bool = @splat(false);
        for (0..Slot.count) |i| {
            const offset = @sizeOf(val.String) * i;
            const bucket = (offset >> key_shift) & (Slot.count - 1);
            try std.testing.expect(!seen[bucket]);
            seen[bucket] = true;
        }
    }
}
