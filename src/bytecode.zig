const std = @import("std");
const builtin = @import("builtin");
pub const Value = @import("value.zig").Value;
pub const Loc = @import("lexer.zig").Loc;
pub const Index = u32;
pub const none = std.math.maxInt(Index);
pub const ShellIntrinsic = enum(u8) {
    IsSmi,
    _IsSmi,
    MaxSmi,
    IsEfficiencyModeEnabled,
    SetBatterySaverMode,
    SetPriorityBestEffort,
    SetPriorityUserVisible,
    SetPriorityUserBlocking,
    AllocateHeapNumber,
    CompleteInobjectSlackTracking,
    VerifyType,
    MajorGCForCompilerTesting,
    Is64Bit,
    IsArray,
    IsJSReceiver,
    SymbolIsPrivate,
    IsUndefinedDoubleEnabled,
    HasPackedElements,
    GetProperty,
    GetCallable,
    GetUndetectable,
    ToLength,
    ToName,
    ToString,
    ToNumber,
    FlattenString,
    ConstructDouble,
    Call,
    Apply,
    Typeof,
    Equal,
    NotEqual,
    StrictEqual,
    StrictNotEqual,
    LessThan,
    LessThanOrEqual,
    GreaterThan,
    GreaterThanOrEqual,
    CreateIterResultObject,
    GetPrivateMember,
    RuntimeEvaluateREPL,
    PrepareFunctionForOptimization,
    EnsureFeedbackVectorForFunction,
    ArrayBufferDetach,
    ArrayBufferSetDetachKey,
    ArrayBufferMaxByteLength,
    AtomicsNumWaitersForTesting,
    AtomicsNumUnresolvedAsyncPromisesForTesting,
    SetAllowAtomicsWait,
    NormalizeElements,
    HasOwnConstDataProperty,
    HasFastElements,
    PerformMicrotaskCheckpoint,
    EnqueueMicrotask,
    GeneratorGetFunction,
    DebugCollectCoverage,
    DebugToggleBlockCoverage,
    DebugTogglePreciseCoverage,
    GetGeneratorScopeCount,
    GetGeneratorScopeDetails,
    SetGeneratorScopeVariableValue,
    FunctionGetScriptSource,
    FunctionGetSourceCode,
    FunctionGetScriptSourcePosition,
    GetInitializerFunction,
    CreateAsyncFromSyncIterator,
    GetAbstractModuleSource,
    OptimizeObjectForAddingMultipleProperties,
    ArraySpeciesProtector,
    PromiseSpeciesProtector,
    RegExpSpeciesProtector,
    TypedArraySpeciesProtector,
    ArrayIteratorProtector,
    MapIteratorProtector,
    SetIteratorProtector,
    StringIteratorProtector,
    StringWrapperToPrimitiveProtector,
    IsConcatSpreadableProtector,
    NoElementsProtector,
    AbortJS,
    OptimizeFunctionOnNextCall,
    NeverOptimizeFunction,
    DeoptimizeFunction,
    ClearFunctionFeedback,
    GetOptimizationStatus,
    InYoungGeneration,
    HasFastProperties,
    HasObjectElements,
    HasDoubleElements,
    HasSmiElements,
    HasDictionaryElements,
    HasHoleyElements,
    HasSloppyArgumentsElements,
    CreatePrivateSymbol,
    HaveSameMap,
    HeapObjectVerify,
    SetAllocationTimeout,
    RegexpTypeTag,
    RegexpQuickCheckRejects,
    OptimizeOsr,
    DeoptimizeNow,
    _DeoptimizeNow,

    /// These intrinsics evaluate their arguments first. The bytecode for
    /// the actual operation is shared with the ordinary JS operators.
    pub fn operator(op: ShellIntrinsic) ?Op {
        return switch (op) {
            .Typeof => .typeof,
            .Equal => .eq,
            .NotEqual => .ne,
            .StrictEqual => .strict_eq,
            .StrictNotEqual => .strict_ne,
            .LessThan => .lt,
            .LessThanOrEqual => .le,
            .GreaterThan => .gt,
            .GreaterThanOrEqual => .ge,
            else => null,
        };
    }

    pub fn arity(op: ShellIntrinsic) usize {
        if (op.operator()) |inst| return if (inst == .typeof) 1 else 2;
        return switch (op) {
            .DebugCollectCoverage, .OptimizeOsr, .DeoptimizeNow, ._DeoptimizeNow, .PerformMicrotaskCheckpoint, .GetAbstractModuleSource => 0,
            .MaxSmi,
            .IsEfficiencyModeEnabled,
            .SetPriorityBestEffort,
            .SetPriorityUserVisible,
            .SetPriorityUserBlocking,
            .AllocateHeapNumber,
            .MajorGCForCompilerTesting,
            .ArrayBufferMaxByteLength,
            .Is64Bit,
            .GetUndetectable,
            .IsUndefinedDoubleEnabled,
            .ArraySpeciesProtector,
            .PromiseSpeciesProtector,
            .RegExpSpeciesProtector,
            .TypedArraySpeciesProtector,
            .ArrayIteratorProtector,
            .MapIteratorProtector,
            .SetIteratorProtector,
            .StringIteratorProtector,
            .StringWrapperToPrimitiveProtector,
            .IsConcatSpreadableProtector,
            .NoElementsProtector,
            => 0,
            .Apply => 5,
            .SetGeneratorScopeVariableValue => 4,
            .GetGeneratorScopeDetails, .HasOwnConstDataProperty => 2,
            .AtomicsNumWaitersForTesting, .AtomicsNumUnresolvedAsyncPromisesForTesting => 2,
            .ArrayBufferSetDetachKey, .Call, .ConstructDouble, .GetProperty => 2,
            .GetPrivateMember, .CreateIterResultObject, .OptimizeObjectForAddingMultipleProperties, .SetAllocationTimeout, .RegexpQuickCheckRejects, .HaveSameMap => 2,
            else => 1,
        };
    }
};
pub const Mode = enum { off, auto, baseline, optimized };
pub const Tier = enum { baseline, optimized };
pub const Status = enum(u32) { done, tail, taken, failed, optimize, suspended, deopt, call_child };

/// Register zero holds the completion value. Registers 1 and 2 are reserved
/// for this and new.target. A call's arguments occupy consecutive registers.
pub const Op = enum(u8) {
    module_binding,
    import_meta,
    dynamic_import,
    intrinsic,
    coverage,
    number_hint,
    eval_env,
    // Copy c + 1 consecutive binding cells from capture b to register a.
    eval_binding,
    eval_declare,
    constant,
    bigint,
    move,
    argument,
    rest,
    arguments,
    callee,
    declare_local,
    init_local,
    read_local,
    write_local,
    clone_local,
    read_up,
    write_up,
    const_error,
    reference_error,
    with_enter,
    with_lookup,
    with_get,
    with_set,
    declare_global,
    init_global,
    resolve_global,
    read_global,
    write_global,
    typeof_global,
    delete_global,
    closure,
    name_function,
    template_object,
    array,
    object,
    regexp,
    push,
    spread,
    copy_props,
    object_rest,
    get,
    set,
    define,
    remove,
    set_proto,
    decorate,
    get_super,
    class,
    private_key,
    field,
    static_block,
    call,
    construct,
    call_super,
    require_object,
    iterator,
    delegate,
    delegate_result,
    next,
    next_async,
    unpack_step,
    close,
    close_async,
    close_check,
    resource_new,
    resource_add,
    resource_next,
    resource_error,
    add,
    sub,
    mul,
    div,
    mod,
    pow,
    band,
    bor,
    bxor,
    shl,
    shr,
    ushr,
    eq,
    ne,
    strict_eq,
    strict_ne,
    lt,
    le,
    gt,
    ge,
    has,
    instance,
    not,
    neg,
    pos,
    bnot,
    typeof,
    type_is,
    to_string,
    to_key,
    index_key,
    to_numeric,
    inc,
    dec,
    jump,
    loop,
    if_true,
    if_false,
    if_nullish,
    if_not_nullish,
    if_defined,
    throw,
    catch_value,
    ret,
    generator_start,
    yield,
    await_value,
    argument_get,

    pub fn bitwise(op: Op) bool {
        return switch (op) {
            .band, .bor, .bxor, .shl, .shr, .ushr, .bnot => true,
            else => false,
        };
    }
};

/// ECMAScript typeof results. No value has the sentinel type.
pub const RuntimeType = enum(u8) {
    number,
    string,
    boolean,
    object,
    function,
    undefined,
    symbol,
    bigint,
    never,
    pub fn parse(name: []const u8) RuntimeType {
        return std.meta.stringToEnum(RuntimeType, name) orelse .never;
    }
};

pub const Feedback = enum {
    cold,
    number,
    word,
    wide_offset,
    bigint,
    generic,
    objects,
    nullable_objects,
    symbols,
    strings,
    interned_strings,
    string_add,
    integer_join,
    bound_argument,
    first_true,
    first_false,
    second_true,
    second_false,
    unchanged_write,
    present_element,
    numeric_literal_element,
    numeric_inline_element,
    signed_element,
    unsigned_element,
    missing_store,
    short_array,
    sized_array,
    record_copy,
    record_keys,
    array_values,
    view_length,
    view_bytes,
    view_offset,
    view_buffer,
    view_method,
    number_boolean,
    boolean_number,
    named_membership,

    pub fn viewAccessor(value: Feedback) bool {
        return switch (value) {
            .view_length, .view_bytes, .view_offset, .view_buffer => true,
            else => false,
        };
    }

    pub fn callFlag(value: Feedback) bool {
        return switch (value) {
            .first_true, .first_false, .second_true, .second_false => true,
            else => false,
        };
    }
};

pub const Intrinsic = enum(u8) {
    unobserved,
    unsupported,
    fast_api,
    fast_api_undefined,
    math,
    sum_precise,
    to_bigint,
    string_call,
    string_replace,
    is_array,
    object_keys,
    object_assign,
    object_freeze,
    object_seal,
    has_own,
    own_method,
    own_call,
    function_call,
    math_call,
    math_bound,
    bound_next,
    array_values,
    regexp_test,
    regexp_exec,
    promise_resolve,
    promise_then,
    queue_microtask,
    collator_compare,
    localeCompare,
    slice,
    substring,
    substr,
    includes,
    startsWith,
    endsWith,
    indexOf,
    lastIndexOf,
    trim,
    trimStart,
    trimEnd,
    map_get,
    map_has,
    map_delete,
    map_set,
    set_has,
    set_delete,
    set_add,
    array_includes,
    array_index_of,
    array_last_index_of,
    array_sort,
    array_for_each,
    array_slice,
    typed_slice,
    array_concat,
    array_from,
    array_shift,
    array_unshift,
    array_reverse,
    array_fill,
    array_copyWithin,
    array_with,
    array_toReversed,
    array_splice,
    array_toSpliced,
    math_forEach,
    math_map,
    math_filter,
    math_find,
    math_findIndex,
    math_findLast,
    math_findLastIndex,
    math_some,
    math_every,
    math_reduce,
    math_reduceRight,
    push,
    pop,
    charAt,
    at,
    charCodeAt,
    codePointAt,
    json_parse,
    json_stringify,
    data_get,
    data_set,
    function_bind,
    number_call,
    boolean_call,

    pub fn globalConversion(kind: Intrinsic) bool {
        return kind == .to_bigint or kind == .number_call or kind == .boolean_call;
    }

    pub fn stringSearch(kind: Intrinsic) bool {
        return switch (kind) {
            .startsWith, .endsWith, .includes, .indexOf, .lastIndexOf => true,
            else => false,
        };
    }

    pub fn arrayMath(kind: Intrinsic) bool {
        return @backingInt(kind) >= @backingInt(Intrinsic.math_forEach) and @backingInt(kind) <= @backingInt(Intrinsic.math_reduceRight);
    }

    pub fn arraySearch(kind: Intrinsic) bool {
        return kind == .array_includes or kind == .array_index_of or kind == .array_last_index_of;
    }

    pub fn returnsCharacter(kind: Intrinsic) bool {
        return kind == .charAt or kind == .at;
    }

    pub fn readsCharacter(kind: Intrinsic) bool {
        return kind.returnsCharacter() or kind == .charCodeAt or kind == .codePointAt;
    }
};

/// Layout observed by an indexed load or store. The native loop checks the
/// actual receiver again on each entry, including entry by OSR.
pub const Indexed = enum(u8) {
    dense,
    int8,
    uint8,
    int16,
    uint16,
    int32,
    uint32,
    float32,
    float64,
    ascii,
    map_value,
    char_unit,
    char_point,
    pub fn isCharacter(kind: Indexed) bool {
        return kind == .char_unit or kind == .char_point;
    }
    pub fn from(kind: @import("heap.zig").Element) ?Indexed {
        return switch (kind) {
            inline .int8, .uint8, .int16, .uint16, .int32, .uint32, .float32, .float64 => |k| @field(Indexed, @tagName(k)),
            else => null,
        };
    }
    pub fn mask(kind: Indexed) u16 {
        return @as(u16, 1) << @intCast(@backingInt(kind));
    }
    pub fn scale(kind: Indexed) u8 {
        return switch (kind) {
            .int8, .uint8, .ascii => 0,
            .char_unit, .char_point => unreachable, // Resolved at entry to ascii or uint32.
            .int16, .uint16 => 1,
            .int32, .uint32, .float32 => 2,
            .dense, .float64 => 3,
            .map_value => 4,
        };
    }
};
/// Shape IDs determine whether the slots are embedded. A separate backing
/// array must be loaded from the current receiver on every access.
pub const PropertyEntry = extern struct {
    key: u64 = 0,
    shape: u32 = 0,
    offset: u32 = 0,

    pub fn embedded(entry: PropertyEntry) ?u32 {
        const shapes = @import("shapes.zig");
        if (!shapes.inlineSlots(entry.shape)) return null;
        std.debug.assert(entry.offset < shapes.record_capacity * @sizeOf(Value));
        return @import("heap.zig").Object.payloadOffset(.ordinary) + entry.offset;
    }
};
/// An own dictionary entry (layout zero), or a key missing from an
/// immutable receiver layout. A nonzero revision uniquely identifies
/// the object holding the descriptor and its current storage.
/// Never follow the weak address before testing the live object's revision.
pub const PrototypeCache = extern struct {
    key: u64 = 0,
    layout: usize = 0,
    address: usize = 0,
    revision: u32 = 0,
    descriptor: bool = false,
};
/// Feedback for a static key on a primitive. The prototype slot is
/// weak. Machine code must check the current realm's prototype revision
/// before dereferencing address. A string length is an own property.
pub const PrimitiveCache = extern struct {
    pub const Type = enum(u8) { unseen, length, string, number, boolean, symbol, bigint };
    address: usize = 0,
    revision: u32 = 0,
    // A second guard covers an inherited field or absence all the way
    // through Object.prototype. A zero address then represents undefined.
    parent_revision: u32 = 0,
    kind: Type = .unseen,
    refreshes: u8 = 0,
    pub const parent_offset = @offsetOf(@import("vm.zig").Realm, "prototypes") +
        @as(u32, @backingInt(@import("vm.zig").Proto.object)) * @sizeOf(Value);
    pub fn tag(k: Type) @import("value.zig").Tag {
        return switch (k) {
            .string, .length => .string,
            .number => .number,
            .boolean => .primitive,
            .symbol => .symbol,
            .bigint => .bigint,
            .unseen => unreachable,
        };
    }
    pub fn proto(k: Type) @import("vm.zig").Proto {
        return switch (k) {
            .string, .length => .string,
            .number => .number,
            .boolean => .boolean,
            .symbol => .symbol,
            .bigint => .bigint,
            .unseen => unreachable,
        };
    }
    pub fn offset(k: Type) u32 {
        return @offsetOf(@import("vm.zig").Realm, "prototypes") + @as(u32, @backingInt(proto(k))) * @sizeOf(Value);
    }
};
/// One immutable field name, many receiver layouts. A collision evicts
/// one hint. Every hit compares the full ID and loads the current storage.
/// Both native backends use the low 24 bits for the shape and the high
/// byte for the field number. See the allocation limits in shapes.zig.
pub const ShapeTable = struct {
    pub const initial = 64;
    pub const limit = 512;
    pub const collision_limit = 512;
    const Slot = packed struct(u32) { shape: u24 = std.math.maxInt(u24), index: u8 = 0 };
    small: [initial]Slot = @splat(.{}),
    data: [*]Slot,
    mask: u32 = initial - 1,
    remaining: u16 = collision_limit,

    // Initialize in final storage. Generated code reads data and mask
    // from this address so a resize needs no recompilation.
    pub fn init(table: *ShapeTable) void {
        table.* = .{ .data = &table.small };
    }

    // A bytecode site owns its allocations. An inlined read allocates
    // both the table and any additional slots in the image's arena.
    pub fn destroy(table: *ShapeTable, a: std.mem.Allocator) void {
        if (table.mask == limit - 1) a.free(table.data[0..limit]);
        a.destroy(table);
    }

    fn bucket(table: *const ShapeTable, shape: u32) usize {
        // The low bit selects inline or external storage.
        return (shape >> 1) & table.mask;
    }

    pub fn get(table: *const ShapeTable, shape: u32) ?usize {
        const slot = table.data[table.bucket(shape)];
        return if (slot.shape == shape) slot.index else null;
    }

    pub fn put(table: *ShapeTable, shape: u32, index: usize, a: ?std.mem.Allocator) void {
        if (shape <= @import("shapes.zig").array) return;
        const slot = &table.data[table.bucket(shape)];
        const previous = slot.shape;
        slot.* = .{ .shape = @intCast(shape), .index = @intCast(index) };
        const allocator = a orelse return;
        if (table.remaining == 0 or previous == std.math.maxInt(u24) or previous == shape) return;
        table.remaining -= 1;
        if (table.remaining == 0) table.grow(allocator);
    }

    // Try once, only after repeated collisions. A failed allocation
    // leaves the short table usable, including the most recent fill.
    fn grow(table: *ShapeTable, a: std.mem.Allocator) void {
        const slots = a.alloc(Slot, limit) catch return;
        @memset(slots, .{});
        table.data = slots.ptr;
        table.mask = limit - 1;
        for (table.small) |old| if (old.shape != std.math.maxInt(u24)) {
            slots[table.bucket(old.shape)] = old;
        };
    }

    pub fn learn(table: *ShapeTable, entry: PropertyEntry) void {
        table.put(entry.shape, entry.offset / @sizeOf(Value), null);
    }
};

pub const PropertyCache = extern struct {
    pub const ways = 4;
    const Entries = [ways]PropertyEntry;
    const none_yet: Entries = @splat(.{});
    details: ?*Extra = null,
    // Empty sites share read-only zeroes. A published entry array
    // remains at the same address for the lifetime of native probes.
    entries: *const Entries = &none_yet,
    // Inst.e selects the active member for the lifetime of this cache.
    // Computed sites (e == 0) retain their guarded literal even if the
    // entries rotate. Symbols stay weak. Fixed sites store only IDs.
    key: extern union {
        computed: Value,
        fixed: ?*ShapeTable,
    } = .{ .fixed = null },
    paths: ?*@import("access_path.zig").Cache = null,
    // One-based last verified slot. Zero means no successful access yet.
    dictionary_hint: u32 = 0,
    // Element representations observed at an otherwise numeric read.
    // A site only grows this set, bounding its recompilations.
    element_kinds: u16 = 0,
    array_access: enum(u8) { unseen, dense, mixed } = .unseen,
    observed: packed struct(u8) {
        mixed_keys: bool = false,
        // The site has inserted an own array element at least once.
        dense_insert: bool = false,
        // Reading String length needs no weak prototype address.
        length: bool = false,
        reserved: u5 = 0,
    } = .{},
    runtime_key: bool = false,
    dictionary_key: bool = false,
    compiled_shapes: u8 = 0,
    compiled_paths: u8 = 0,
    pending_migration: bool = false,
    next: u8 = 0,
    // Candidate distance to a caller with the same receiver as the
    // observed field value. Never retains an object or a frame.
    receiver_distance: u8 = 0,

    const Extra = struct { primitive: PrimitiveCache = .{}, prototype: PrototypeCache = .{} };

    pub inline fn readPrimitive(site: *const PropertyCache) *const PrimitiveCache {
        if (site.observed.length) return &.{ .kind = .length };
        const feedback = site.details orelse return &.{};
        return &feedback.primitive;
    }

    pub inline fn ensureDetails(site: *PropertyCache, f: *@import("vm.zig").Frame) ?*Extra {
        if (site.details) |known| return known;
        return site.newDetails(f);
    }

    // Only the program owning the access can retain the auxiliary
    // data. A helper with a borrowed site may always skip feedback.
    noinline fn newDetails(site: *PropertyCache, f: *@import("vm.zig").Frame) ?*Extra {
        const unit = f.code.owner orelse return null;
        const ins = f.code.insts;
        // A fused pair can still have its PC on the first access.
        if (f.pc >= ins.len) return null;
        if (ins[f.pc].cache() != site and
            (f.pc + 1 >= ins.len or ins[f.pc + 1].cache() != site)) return null;
        if (unit.details_pool.len == 0) {
            defer unit.account(f.vm);
            unit.details_pool = unit.arena.allocator().alloc(Extra, 8) catch return null;
        }
        const added = &unit.details_pool[0];
        unit.details_pool = unit.details_pool[1..];
        added.* = .{};
        site.details = added;
        return added;
    }

    pub inline fn readPrototype(site: *const PropertyCache) *const PrototypeCache {
        const feedback = site.details orelse return &.{};
        return &feedback.prototype;
    }

    pub fn fixedTable(site: *PropertyCache, a: std.mem.Allocator) ?*ShapeTable {
        // Keep the special array length guard and fall back to ordinary
        // comparisons if the optional table cannot be allocated.
        for (site.entries) |entry| if (entry.shape <= @import("shapes.zig").array) return null;
        if (site.key.fixed) |table| return table;
        const table = a.create(ShapeTable) catch return null;
        table.init();
        for (site.entries) |entry| table.learn(entry);
        site.key.fixed = table;
        return table;
    }

    pub fn specializeKey(site: *PropertyCache) bool {
        if (site.observed.mixed_keys) return false;
        const first = site.entries[0];
        if (first.shape == 0 and site.readPrototype().revision == 0) return false;
        const key = if (first.shape != 0) first.key else site.readPrototype().key;
        if (site.readPrototype().revision != 0 and site.readPrototype().key != key) return false;
        for (site.entries) |entry| {
            if (entry.shape == 0) break;
            if (entry.key != key) return false;
        }
        // The next optimized image may only replace a retired one.
        site.key.computed = .{ .bits = key };
        return true;
    }

    // Only a program-owned block may be modified. Keep all casts
    // from the shared read-only view behind this identity check.
    fn ownedEntries(site: *PropertyCache) ?*Entries {
        if (site.entries == &none_yet) return null;
        return @constCast(site.entries);
    }

    /// Forget observations without moving storage referred to by
    /// callers that outlive this optimized image.
    pub fn clearFeedback(site: *PropertyCache) void {
        if (site.details) |extra| extra.* = .{};
        if (site.ownedEntries()) |entries| entries.* = none_yet;
        site.* = .{ .details = site.details, .entries = site.entries };
    }

    noinline fn writable(site: *PropertyCache, f: *@import("vm.zig").Frame) ?*Entries {
        if (site.ownedEntries()) |entries| return entries;
        const unit = f.code.owner orelse return null;
        if (f.pc >= f.code.insts.len or f.code.insts[f.pc].cache() != site) return null;
        if (unit.entry_pool.len == 0) {
            defer unit.account(f.vm);
            unit.entry_pool = unit.arena.allocator().alloc(Entries, 16) catch return null;
        }
        const active = &unit.entry_pool[0];
        unit.entry_pool = unit.entry_pool[1..];
        active.* = none_yet;
        site.entries = active;
        return active;
    }

    pub fn loadedEntries(site: *PropertyCache, count: usize) []PropertyEntry {
        if (count == 0) return &.{};
        return site.ownedEntries().?[0..count];
    }

    pub fn record(site: *PropertyCache, f: *@import("vm.zig").Frame, key: Value, shape: u32, offset: u32) void {
        // Program references are scanned only during full collections.
        std.debug.assert(key.isString() and key.ptr(@import("value.zig").String).header.kind == .literal);
        for (site.entries) |entry| {
            if (entry.shape == 0) break;
            if (entry.key == key.bits and entry.shape == shape) return;
        }
        const current = site.writable(f) orelse return;
        current[site.next] = .{ .key = key.bits, .shape = shape, .offset = offset };
        site.next = (site.next + 1) % ways;
    }
};
pub const EvalBinding = struct {
    name: []const u8,
    kind: Binding,
    from: Capture,
    policy: enum { outer, reuse, forbid },
};
pub const EvalScope = struct {
    bindings: []const EvalBinding = &.{},
    owner: Kind = .script,
    env: []const u8 = "",
    forbid_arguments: bool = false,
    strict: bool = false,
    cached: ?*Code = null,
};
/// A global slot belongs to one realm and one version of its environment.
/// Never load its address before both guards. Structural changes can move
/// dictionary entries and the global lexical hash table.
pub const GlobalCache = extern struct {
    realm: usize = 0,
    epoch: u64 = 0,
    address: usize = 0,
    // Equal to epoch only for writable slots. A store can check the
    // environment version and permission with a single comparison.
    write_epoch: u64 = 0,
};

pub const Inst = struct {
    op: Op,
    a: Index = 0,
    b: Index = 0,
    // For if_true and if_false, 1 means the condition is dead on both edges.
    // A nonzero d on that branch records the start PC plus one and
    // e records the first scratch register released on both edges.
    // For constant, 1 marks a name used only by static property accesses.
    // For array, e=0 denotes literal constants, e=1 packed registers and
    // e=2 a register range that contains a hole. For literal arrays the
    // compiler marks an entirely numeric range with .number feedback.
    c: Index = 0,
    d: Index = 0,
    // For get/set/remove/argument_get, zero denotes a dynamic key. Otherwise e-1 is
    // the constant index for the immutable name at this site.
    // For local and captured binding accesses with a name, e is its byte length.
    // For yield and await_value, bit 0 requests a delegated iterator
    // result. The high bits give the number of registers to retain.
    e: Index = 0,
    handler: Index = none,
    feedback: Feedback = .cold,
    indexed: Indexed = .dense,
    // One-based index into Program.extra. Calls keep secondary targets.
    // Constructors keep a forwarded initializer here. A forwarded Math
    // call can keep a second weak identity without growing the instruction.
    extra_targets: u16 = 0,
    tail: bool = false,
    // Reuse the byte that carries strict mode for a saturating call
    // count. Sampling baseline sites adds no bytes to the instruction.
    flags: packed struct(u8) {
        strict: bool = false,
        samples: u7 = 0,
    } = .{},
    slot: Slot = .empty,
    payload: Payload = .{ .empty = 0 },

    /// These feedback records are mutually exclusive. Keep the tag beside
    /// the one-byte opcode fields, avoiding seven bytes of padding in every
    /// instruction. record() always publishes the payload and its tag together.
    const Payload = extern union {
        empty: usize,
        observed: usize, // Call executed without a stable target.
        // Maximum sign and biased exponent seen on the left of '&'.
        // All negative encodings exceed every finite positive exponent.
        mask_exponent: u16,
        property: *PropertyCache,
        pending_property: usize,
        // A constant array and its enclosing object share this literal site.
        literal_store: *@import("heap.zig").Properties.Store,
        binding: [*]const u8,
        eval: *EvalScope,
        target: *Code,
        builtin: Builtin,
        forward: @import("jit_math_forward.zig").Plan,
    };
    pub const Builtin = extern struct {
        revision: u32 = 0,
        intrinsic: Intrinsic = .unobserved,
        math_op: @import("math_ops.zig").Operation = .abs,
        element: @import("heap.zig").Element = .data,
        via_call: bool = false,
    };
    const Slot = std.meta.FieldEnum(Payload);

    pub inline fn record(ins: *Inst, comptime field: Slot, value: @FieldType(Payload, @tagName(field))) void {
        ins.payload = @unionInit(Payload, @tagName(field), value);
        ins.slot = field;
    }

    pub fn bindingName(ins: *const Inst) []const u8 {
        return if (ins.slot == .binding) ins.payload.binding[0..ins.e] else "";
    }

    pub fn suspensionPrefix(ins: *const Inst) Index {
        std.debug.assert(ins.op == .yield or ins.op == .await_value);
        return ins.e >> 1;
    }

    pub fn argumentsLength(ins: *const Inst, code: *const Code) bool {
        std.debug.assert(ins.op == .argument_get);
        if (ins.e == 0) return false;
        const key = code.constants[ins.e - 1];
        return key.isString() and std.mem.eql(u8, key.bytes(), "length");
    }

    pub inline fn cache(ins: *const Inst) ?*PropertyCache {
        return if (ins.slot == .property) ins.payload.property else null;
    }

    // A literal super read can reuse a data slot on its lookup base.
    // Indexed operations and writes also depend on the actual receiver.
    fn cacheableProperty(ins: *const Inst) bool {
        return ins.d == none or (ins.op == .get and ins.e != 0);
    }

    /// Compact overwrites and property creation can share a write
    /// site. Only transitions carry a successor layout.
    pub fn hasTransition(ins: *const Inst) bool {
        if (ins.op != .set) return false;
        const feedback = ins.cache() orelse return false;
        const paths = feedback.paths orelse return false;
        return paths.count != 0 and paths.entries[0].next != null;
    }
    pub inline fn evalScope(ins: *const Inst) ?*EvalScope {
        return if (ins.slot == .eval) ins.payload.eval else null;
    }
    pub inline fn callTarget(ins: *const Inst) ?*Code {
        return if (ins.slot == .target) ins.payload.target else null;
    }
    pub inline fn builtinCall(ins: *const Inst) Builtin {
        return if (ins.slot == .builtin) ins.payload.builtin else .{};
    }
};

pub const Capture = struct { local: bool, index: Index };
pub const Kind = enum { script, module, function, arrow, method, constructor, derived };
pub const Binding = enum(u8) { variable, lexical, constant, function, parameter, self };
pub const PropertyKind = enum(u8) { normal, method, getter, setter };
/// Class-valued field initializer receives the already converted key.
pub const field_name_arg = 32;

pub const ClassElement = struct {
    key: Index = none,
    value: Index,
    decorators: Index = none,
    kind: enum { method, getter, setter, field, accessor, block },
    static: bool,
    inferred: bool = false,
};
/// One lifetime for a source file, its nested functions, literals and
/// executable images. The program itself lives in its arena. Only code
/// explicitly held by a host or module registry is pinned across collections.
pub const TargetSet = struct {
    count: u8 = 0,
    // Monotonic heap revision, never a strong reference to the function.
    partner_revision: u32 = 0,
    targets: [3]*Code = undefined,
    pub fn items(self: *const TargetSet) []const *Code {
        return self.targets[0..self.count];
    }
};
pub const Program = struct {
    script: @import("source_info.zig") = .{},
    script_hash: Value = Value.undef,
    extra: std.ArrayList(TargetSet) = .empty,
    arena: std.heap.ArenaAllocator,
    parent: ?*Program = null,
    // Compilation inputs for validating dynamically created bytecode.
    eval_site: ?*EvalScope = null,
    dynamic_params_end: ?usize = null,
    marked: bool = false,
    gray_next: ?*Program = null,
    pinned: bool = true,
    coverage_pending: bool = false,
    accounted_size: usize = 0,
    spare_caches: []PropertyCache = &.{},
    details_pool: []PropertyCache.Extra = &.{},
    // Entry arrays outlive all native code holding their addresses.
    entry_pool: []PropertyCache.Entries = &.{},
    references: std.ArrayList(*Inst) = .empty,
    templates: std.AutoHashMapUnmanaged(struct { site: *const Inst, realm: *const anyopaque }, Value) = .empty,

    fn ensureTargets(unit: *Program, vm: *@import("vm.zig").Engine, site: *Inst) ?*TargetSet {
        if (site.extra_targets == 0) {
            if (unit.extra.items.len >= std.math.maxInt(u16)) return null;
            unit.extra.append(unit.arena.allocator(), .{}) catch return null;
            site.extra_targets = @intCast(unit.extra.items.len);
            unit.account(vm);
        }
        return &unit.extra.items[site.extra_targets - 1];
    }

    pub fn rememberPartner(unit: *Program, vm: *@import("vm.zig").Engine, site: *Inst, revision: u32) void {
        const set = unit.ensureTargets(vm, site) orelse return;
        set.partner_revision = revision;
    }

    /// JS calls keep their first code pointer in the instruction. A
    /// Function.prototype.call site needs that slot for the builtin's
    /// revision, so its entire set of forwarded codes lives here.
    pub fn rememberTarget(unit: *Program, vm: *@import("vm.zig").Engine, site: *Inst, code: *Code) ?u8 {
        const set = unit.ensureTargets(vm, site) orelse return null;
        if (set.count == set.targets.len) return null;
        for (set.items()) |old| if (old == code) return null;
        set.targets[set.count] = code;
        set.count += 1;
        return set.count;
    }

    pub fn attach(unit: *Program, code: *Code) void {
        code.owner = unit;
        for (code.constants) |value| if (value.isString()) {
            const s = value.ptr(@import("value.zig").String);
            std.debug.assert(s.header.kind == .literal);
            s.storage.large.source.owner = unit;
        };
        for (code.children) |child| unit.attach(child);
    }

    pub fn account(unit: *Program, vm: *@import("vm.zig").Engine) void {
        const size = unit.arena.queryCapacity() + unit.references.capacity * @sizeOf(*Inst);
        const growth = size - unit.accounted_size;
        vm.stats.program_bytes += growth;
        vm.heap.external_since_gc +|= growth;
        unit.accounted_size = size;
    }
};

/// Non-computed, distinct, ordinary data fields in source order. Layouts
/// are immutable and live for the lifetime of the engine's shape table.
pub const Literal = struct {
    names: []const []const u8,
    sparse_indices: bool,
    layout: ?*@import("shapes.zig").Layout = null,
};

pub const Callbacks = struct {
    images: [2]?Image = .{ null, null },
    tried: [2]bool = .{ false, false },
};

/// The frequent direct entry checks all tier transitions with one byte
/// load. The low two bits are also read by generated inline call guards.
pub const TierState = packed struct(u8) {
    request: enum(u2) { normal, next, never } = .normal,
    retire_image: bool = false,
    clear_feedback: bool = false,
    invalidated: bool = false,
    reserved: u3 = 0,

    pub fn stable(state: TierState) bool {
        return @as(u8, @bitCast(state)) == 0;
    }
};

pub const Code = struct {
    // Resuming a saved frame requires the exact register allocation used by
    // its compiler. An engine can hold code restored from several versions.
    pub const Layout = enum { v2, v3 };
    /// Owned by the same program as the instructions. Most functions,
    /// including every deferred one, can share the empty defaults.
    pub const Tables = struct {
        class_plans: []const []const ClassElement = &.{},
        patterns: []const *const @import("pattern.zig").Program = &.{},
        constructor_source: []const u8 = "",
        field_range: [2]u32 = .{ 0, 0 },
        debug_name: []const u8 = "",
        mapped_args: ?[]const Index = null,
        generator_layout: ?*const @import("generator_scopes.zig").Layout = null,
        literals: []Literal = &.{},
    };

    pub fn tables(code: *const Code) *const Tables {
        return code.extra_tables orelse &.{};
    }

    pub fn ensureTables(code: *Code, a: std.mem.Allocator) !*Tables {
        if (code.extra_tables) |data| return data;
        const data = try a.create(Tables);
        data.* = .{};
        code.extra_tables = data;
        return data;
    }

    register_layout: Layout = .v3,
    extra_tables: ?*Tables = null,
    field_family: ?*@import("shapes.zig").Family = null,
    sealed_layout: ?*@import("shapes.zig").Layout = null,
    profile: ?*@import("profile.zig").Entry = null,
    inline_retry: ?*@import("jit_resume.zig").Retry = null,
    callbacks: ?*Callbacks = null,
    owner: ?*Program = null,
    name: []const u8,
    source: []const u8 = "",
    filename: []const u8 = "<eval>",
    kind: Kind = .function,
    module: ?*@import("module_record.zig").Module = null,
    strict: bool = false,
    generator: bool = false,
    coverage: ?*@import("coverage.zig").Function = null,
    default_ctor: bool = false,
    params_offset: u32 = 0,
    field_init: bool = false,
    async_fn: bool = false,
    length: Index = 0,
    regs: Index,
    insts: []Inst,
    positions: Locations = .{ .compiled = .{} },
    constants: []const Value = &.{},
    keys: []const []const u8 = &.{},
    globals: []GlobalCache = &.{},
    children: []const *Code = &.{},
    captures: []const Capture = &.{},
    simple_parameters: bool = false,
    opaque_source: bool = false,
    forward_pc: Index = none,
    forward_slot: Index = none,
    eval_mode: bool = false,
    repl: bool = false,
    has_templates: bool = false,
    has_tail_calls: bool = false,
    boxed: []const bool = &.{},
    activated: bool = false,
    heat: u32 = 0,
    // A function can get hot from many short calls or from a single
    // long-running loop. Keep a saturated per-invocation high water mark.
    peak_backedges: u8 = 0,
    // A failed attempt to inline a large call tree is remembered only
    // for the current invocation count range. Zero permits an attempt.
    inline_budget: u8 = 0,
    // Structural count collected once during feedback activation.
    call_sites: u8 = 0,
    // Reusable argument and literal selectors. Derived entirely from
    // prepared bytecode, with no references to values or other programs.
    leaf: @import("jit_leaf.zig") = .{},
    baseline: ?*Image = null,
    optimized: ?*Image = null,
    optimized_depth: u32 = 0,
    tiering: TierState = .{},
    jit_failed: bool = false,
    // A copy of this function is waiting for its optimized image.
    compiling: bool = false,
    // The last background copy of this function and its index there.
    copied_by: u32 = 0,
    copied_at: u32 = 0,
    interpreted_feedback: bool = false,
    // Count across image generations so repeated invalidations always
    // reach baseline, even when every replacement exits immediately.
    deferred_exits: u8 = 0,

    /// Deferred functions have a parse origin in place of an emitted
    /// line table. No per-body instruction needs to own the origin.
    pub const Locations = union(enum) {
        const Positions = @import("positions.zig").Positions;
        pending: *const @import("lazy.zig").Deferred,
        compiled: Positions,

        pub fn at(self: *const Locations, pc: usize) @import("lexer.zig").Loc {
            if (self.* == .pending) return .{};
            return self.compiled.at(pc);
        }
    };

    pub fn deferred(code: *const Code) ?*const @import("lazy.zig").Deferred {
        if (code.positions == .pending) return code.positions.pending;
        return null;
    }

    /// The interpreter can collect the same feedback as baseline code
    /// before automatic optimization of a large script.
    pub fn hasFeedback(code: *const Code) bool {
        return code.interpreted_feedback or code.baseline != null;
    }

    // A fixed property has no cache-owned root. Missing feedback is
    // treated as cold by native compilation until an access first runs.
    // Do all fallible work before installing the stable program address.
    pub noinline fn initProperty(code: *Code, vm: *@import("vm.zig").Engine, pc: Index) error{OutOfMemory}!Inst {
        const unit = code.owner.?;
        const ins = &code.insts[pc];
        std.debug.assert(code.activated and ins.slot == .pending_property and ins.e != 0 and (ins.op == .get or ins.op == .set));
        if (unit.spare_caches.len == 0) {
            defer unit.account(vm);
            unit.spare_caches = try unit.arena.allocator().alloc(PropertyCache, 16);
        }
        const site = &unit.spare_caches[0];
        unit.spare_caches = unit.spare_caches[1..];
        site.* = .{};
        ins.record(.property, site);
        return ins.*;
    }

    /// Inline caches have stable addresses for the lifetime of native code.
    /// Only functions entered by this program need storage or GC visitation.
    /// Reserve everything before publishing any new GC edges, allowing a
    /// failed allocation to be retried without duplicate references.
    pub fn activate(code: *Code, vm: *@import("vm.zig").Engine) error{OutOfMemory}!void {
        if (code.activated) return;
        const unit = code.owner orelse return;
        try code.prepare(vm);
        var properties: usize = 0;
        var computed: usize = 0;
        var calls: usize = 0;
        var globals_needed = false;
        for (code.insts) |ins| switch (ins.op) {
            .get, .set => if (ins.cacheableProperty()) {
                properties += 1;
                computed += @intFromBool(ins.e == 0);
            },
            .call, .construct => calls += 1,
            .iterator => calls += @intFromBool(ins.c == 0),
            .read_global, .typeof_global, .write_global, .resolve_global => globals_needed = true,
            else => {},
        };
        code.call_sites = @intCast(@min(calls, std.math.maxInt(u8)));
        if (properties == 0 and calls == 0 and !globals_needed) {
            code.activated = true;
            return;
        }
        defer unit.account(vm);
        const a = unit.arena.allocator();
        try unit.references.ensureUnusedCapacity(vm.heap.programAllocator(), computed + calls);
        const lazy_sites = vm.options.jit == .auto and vm.heap.budget == null and
            !vm.options.dialect.native_syntax and unit.script.source.len >= 64 * 1024 and properties > computed;

        const caches = try a.alloc(PropertyCache, if (lazy_sites) computed else properties);
        if (globals_needed) {
            code.globals = try a.alloc(GlobalCache, code.keys.len);
            @memset(code.globals, .{});
        }
        @memset(caches, .{});
        code.activated = true;
        var i: usize = 0;
        for (code.insts) |*ins| switch (ins.op) {
            .get, .set => if (ins.cacheableProperty()) {
                if (lazy_sites and ins.e != 0) {
                    ins.record(.pending_property, 0);
                    continue;
                }
                if (ins.e == 0) caches[i].key = .{ .computed = Value.undef };
                ins.record(.property, &caches[i]);
                i += 1;
                // A fixed name is always code.constants[e - 1]. Program.attach
                // already assigned that literal to this unit. Computed sites
                // may receive a literal belonging to a different program.
                if (ins.e == 0) unit.references.appendAssumeCapacity(ins) else if (std.debug.runtime_safety) {
                    const key = code.constants[ins.e - 1];
                    std.debug.assert(key.isString() and key.ptr(@import("value.zig").String).storage.large.source.owner == unit);
                }
            },
            .call, .construct => unit.references.appendAssumeCapacity(ins),
            .iterator => if (ins.c == 0) {
                unit.references.appendAssumeCapacity(ins);
            },
            else => {},
        };
    }

    /// The register count and argument layout of a deferred function are
    /// unknown. Call this before allocating a frame or inspecting the body.
    pub inline fn prepare(code: *Code, vm: *@import("vm.zig").Engine) error{OutOfMemory}!void {
        if (code.deferred() != null) try vm.materialize(code);
    }

    /// Consecutive argument / init_local pairs for legacy reflection.
    /// The runtime and deopt liveness must agree on which local registers
    /// can still be read through Function.arguments in the d8 dialect.
    pub fn reflectedParameters(code: *const Code) []const Inst {
        if (!code.simple_parameters or code.length == 0 or code.tables().mapped_args != null) return &.{};
        for (code.insts, 0..) |ins, pc| {
            if (ins.op != .argument or ins.b + 1 != code.length) continue;
            const end = pc + 2;
            if (end > code.insts.len) break;
            var start = end;
            while (start >= 2) : (start -= 2) {
                const load = code.insts[start - 2];
                const init = code.insts[start - 1];
                if (load.op != .argument or init.op != .init_local or init.b != load.a) break;
            }
            return code.insts[start..end];
        }
        return &.{};
    }

    pub fn importBase(code: *const Code) []const u8 {
        if (code.owner) |unit| if (unit.script.referrer) |name| return name;
        return code.filename;
    }

    pub fn isBoxed(code: *const Code, reg: Index) bool {
        return reg < code.boxed.len and code.boxed[reg];
    }
    pub fn release(code: *Code, a: std.mem.Allocator) void {
        if (code.callbacks) |cache| {
            for (cache.images) |entry| if (entry) |img| img.deinit(a);
            a.destroy(cache);
        }
        for (code.insts) |ins| if (ins.cache()) |site| {
            if (site.paths) |paths| {
                paths.destroy(a);
                site.paths = null;
            }
            if (ins.e != 0) if (site.key.fixed) |table| {
                table.destroy(a);
                site.key.fixed = null;
            };
        };
        for (code.tables().patterns) |pattern| pattern.cache.deinit();
        if (code.baseline) |img| img.destroy(a);
        if (code.optimized) |img| img.destroy(a);
        for (code.children) |child| child.release(a);
    }
    pub fn dump(code: *const Code) void {
        std.debug.print("\n{s} ({d} registers)\n", .{ code.name, code.regs });
        for (code.insts, 0..) |ins, pc| {
            std.debug.print("{d:>5}  {d:>4}  {t:<20} {d} {d} {d} {d} {d}\n", .{ pc, code.positions.at(pc).line, ins.op, ins.a, ins.b, ins.c, ins.d, ins.e });
        }
        for (code.children) |child| child.dump();
    }
};

pub const supported = (builtin.cpu.arch == .x86_64 or builtin.cpu.arch == .aarch64) and builtin.os.tag == .linux;
pub const Image = struct {
    // Feedback belongs to this image. Its replacement starts at zero.
    refresh_pressure: u8 = 0,
    trained_at: u32 = 0,
    memory: []align(std.heap.page_size_min) u8,
    offsets: []u32,
    specializations: u32,
    shape_sites: u32 = 0,
    forwarded_reads: u32 = 0,
    reused_reads: u32 = 0,
    grouped_reads: u32 = 0,
    branch_sites: u32 = 0,
    register_loops: u32,
    inline_sites: u32,
    recursive_sites: u32,
    inline_data: ?*@import("jit_resume.zig").Storage = null,
    memo: ?*@import("jit_function.zig").Memo = null,
    boolean_result: bool = false,
    constructors: []@import("jit_construct.zig").Program = &.{},
    capture_loops: []@import("jit_capture.zig").Program = &.{},
    collection_loops: []@import("jit_collection.zig").Program = &.{},
    data_views: []@import("jit_data_view.zig").Program = &.{},
    watched_buffers: []u32 = &.{},
    field_shapes: []u32 = &.{},
    global_writes: []Index = &.{},
    global_call_sites: bool = false,
    binding_guard: ?*@import("jit_global.zig").Binding = null,
    indexed_guard: ?*@import("jit_watch.zig").Watch = null,
    string_guard: ?*@import("jit_watch.zig").Watch = null,
    bound_guard: ?*@import("jit_watch.zig").Watch = null,
    regexp_guard: ?*@import("jit_watch.zig").Watch = null,
    promise_guard: ?*@import("jit_watch.zig").Watch = null,
    view_sites: u32 = 0,
    dense_sites: u32 = 0,
    fusions: []@import("jit_fusion.zig").Guard = &.{},
    states: []@import("jit_state.zig").Program = &.{},
    spans: []@import("jit_span.zig").Program = &.{},
    bigints: []@import("jit_bigint.zig").Program = &.{},
    series: []@import("jit_series.zig").Program = &.{},
    outputs: []@import("jit_loop.zig").Output = &.{},

    pub fn destroy(img: *Image, a: std.mem.Allocator) void {
        img.deinit(a);
        a.destroy(img);
    }

    pub fn deinit(img: Image, a: std.mem.Allocator) void {
        if (comptime supported) std.posix.munmap(img.memory);
        a.free(img.offsets);
        if (img.inline_data) |storage| storage.destroy(a);
        if (img.memo) |table| a.destroy(table);
        a.free(img.outputs);
        a.free(img.bigints);
        a.free(img.series);
        a.free(img.capture_loops);
        a.free(img.collection_loops);
        a.free(img.spans);
        a.free(img.states);
        a.free(img.fusions);
        a.free(img.watched_buffers);
        a.free(img.field_shapes);
        a.free(img.global_writes);
        if (img.binding_guard) |guard| guard.destroy(a);
        if (img.indexed_guard) |watch| watch.destroy(a);
        if (img.string_guard) |watch| watch.destroy(a);
        if (img.bound_guard) |watch| watch.destroy(a);
        if (img.regexp_guard) |watch| watch.destroy(a);
        if (img.promise_guard) |watch| watch.destroy(a);
        a.free(img.data_views);
        a.free(img.constructors);
    }

    /// All live values already reside in the frame at any bytecode boundary.
    /// This lets a running loop enter a newly optimized body at its header.
    pub inline fn enter(img: *const Image, frame: *anyopaque, pc: Index) Status {
        const Entry = *const fn (*anyopaque, ?[*]const u8) callconv(.c) Status;
        const entry: Entry = @ptrCast(img.memory.ptr);
        // The first instruction follows the prologue. Only resumption
        // (including OSR) needs to look up a bytecode offset.
        return entry(frame, if (pc == 0) null else img.memory.ptr + img.offsets[pc]);
    }
};

test "a missed feedback allocation leaves shared entries untouched" {
    const vm_mod = @import("vm.zig");
    const a = std.testing.allocator;
    const expect = std.testing.expect;
    var vm = try vm_mod.Engine.init(a, .{});
    defer vm.deinit();
    const before = vm.stats.program_bytes;
    var failing = std.testing.FailingAllocator.init(a, .{ .fail_index = 0 });
    var owner = Program{ .arena = .init(failing.allocator()) };
    defer owner.arena.deinit();
    var left = PropertyCache{};
    var right = PropertyCache{};
    var insts = [_]Inst{
        .{ .op = .get, .d = none, .slot = .property, .payload = .{ .property = &left } },
        .{ .op = .get, .d = none, .slot = .property, .payload = .{ .property = &right } },
    };
    var code = Code{ .name = "pair", .regs = 4, .insts = &insts, .owner = &owner };
    var regs: [4]Value = @splat(Value.undef);
    var frame = vm_mod.Frame{ .vm = &vm, .parent = null, .code = &code, .registers = &regs, .args = &.{}, .callee = Value.undef };
    const empty = right.entries;
    try expect(left.entries == empty);
    try expect(left.writable(&frame) == null);
    try expect(left.ensureDetails(&frame) == null);
    try expect(failing.has_induced_failure);
    try expect(left.entries == empty and left.details == null);
    try expect(vm.stats.program_bytes == before);
    failing.fail_index = std.math.maxInt(usize);
    const first = left.writable(&frame).?;
    first[0] = .{ .shape = 33, .offset = 0 };
    try expect(left.entries != empty and right.entries == empty);
    const details = left.ensureDetails(&frame).?;
    details.primitive.kind = .number;
    frame.pc = 1;
    const second = right.writable(&frame).?;
    second[0] = .{ .shape = 17, .offset = 8 };
    try expect(right.entries != empty and right.entries != left.entries);
    try expect(right.details == null);
    var borrowed = PropertyCache{};
    try expect(borrowed.writable(&frame) == null);
    try expect(borrowed.ensureDetails(&frame) == null);
    frame.pc = 0;
    try expect(left.loadedEntries(1)[0].shape == 33 and second[0].shape == 17);
    try expect(first == left.writable(&frame).? and details == left.ensureDetails(&frame).?);
    try expect(details.primitive.kind == .number and empty[0].shape == 0);
    left.observed.mixed_keys = true;
    left.clearFeedback();
    try expect(left.entries == first and left.details == details);
    try expect(left.entries[0].shape == 0 and !left.observed.mixed_keys);
    try expect(left.readPrimitive().kind == .unseen and second[0].shape == 17);
    borrowed.clearFeedback();
    try expect(borrowed.entries == empty and borrowed.details == null);
    try expect(owner.accounted_size != 0 and vm.stats.program_bytes == before + owner.arena.queryCapacity());
    vm.stats.program_bytes -= owner.accounted_size;
}
