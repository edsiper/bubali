//! Monotonic assumptions shared by the realms of one engine. A mutation
//! retires a shortcut even if JS later restores the original descriptor.
//! The slower path may still prove the specific lookup from live objects.
const rt = @import("vm.zig");
const Object = @import("heap.zig").Object;
const V = @import("value.zig").Value;
const eq = @import("text.zig").eq;
const Name = []const u8;

/// Monotonic dependencies which can be checked directly by compiled code.
pub const Guard = enum {
    function_apply,
    array_iterator,
    no_html_dda,
    no_elements,

    pub fn offset(which: Guard) u32 {
        return switch (which) {
            inline else => |key| @offsetOf(State, @tagName(key)),
        };
    }

    pub fn intact(which: Guard, state: *const State) bool {
        return switch (which) {
            inline else => |key| @field(state.*, @tagName(key)),
        };
    }
};

pub const State = struct {
    array_species: bool = true,
    promise_species: bool = true,
    regexp_species: bool = true,
    typed_species: bool = true,
    array_iterator: bool = true,
    typed_iterator: bool = true,
    function_apply: bool = true,
    map_iterator: bool = true,
    set_iterator: bool = true,
    string_iterator: bool = true,
    string_wrapper: bool = true,
    concat_spreadable: bool = true,
    no_elements: bool = true,
    no_html_dda: bool = true,

    // The well-known symbols are permanent VM roots. Key bytes include
    // their unique identity, so equal descriptions cannot alias them.
    iterator_key: Name = "",
    species_key: Name = "",
    primitive_key: Name = "",
    spread_key: Name = "",

    pub fn init(vm: *const rt.Engine) State {
        return .{
            .iterator_key = vm.sym(.iterator).bytes(),
            .species_key = vm.sym(.species).bytes(),
            .primitive_key = vm.sym(.toPrimitive).bytes(),
            .spread_key = vm.sym(.isConcatSpreadable).bytes(),
        };
    }

    fn constructor(p: *State, obj: *const Object, r: *const rt.Realm) void {
        const v = obj.valueOf();
        switch (obj.data) {
            .array => p.array_species = false,
            .promise => p.promise_species = false,
            .regexp => p.regexp_species = false,
            .view => |view| if (view.kind != .data) {
                p.typed_species = false;
            },
            .ordinary => {
                if (v.is(r.proto(.promise))) p.promise_species = false;
                if (v.is(r.proto(.regexp))) p.regexp_species = false;
                if (p.typed_species) for (r.typed_protos) |proto| {
                    if (v.is(proto)) {
                        p.typed_species = false;
                        break;
                    }
                };
            },
            else => {},
        }
    }

    fn iterator(p: *State, obj: *const Object, r: *const rt.Realm, next: bool) void {
        const v = obj.valueOf();
        const kind = if (obj.data == .iterator) @import("iterator.zig").prototypeKind(obj.data.iterator.kind) else null;
        if (kind == .set_iterator or v.is(r.proto(.set_iterator))) p.set_iterator = false;
        if (kind == .map_iterator or v.is(r.proto(.map_iterator))) p.map_iterator = false;
        if (next) {
            if (kind == .array_iterator or v.is(r.proto(.array_iterator))) p.array_iterator = false;
            if (kind == .string_iterator or v.is(r.proto(.string_iterator))) p.string_iterator = false;
        } else {
            if (obj.data == .array) p.array_iterator = false;
            if (p.typed_iterator) {
                if (obj.data == .view or v.is(r.proto(.typed_array))) p.typed_iterator = false;
                for (r.typed_protos) |proto| if (v.is(proto)) {
                    p.typed_iterator = false;
                    break;
                };
            }
            if (v.is(r.proto(.string))) p.string_iterator = false;
            if (obj.data == .set or v.is(r.proto(.set))) p.set_iterator = false;
            if (v.is(r.proto(.iterator))) {
                p.map_iterator = false;
                p.set_iterator = false;
            }
        }
    }

    fn symbol(p: *State, obj: *const Object, r: *const rt.Realm, key: Name) void {
        const v = obj.valueOf();
        if (eq(key, p.iterator_key)) {
            p.iterator(obj, r, false);
        } else if (eq(key, p.species_key)) {
            if (v.is(r.array_ctor)) p.array_species = false;
            if (v.is(r.promise_ctor)) p.promise_species = false;
            if (v.is(r.regexp_ctor)) p.regexp_species = false;
            if (typedCtor(obj)) p.typed_species = false;
        } else if (eq(key, p.primitive_key)) {
            if (string(obj) or v.is(r.proto(.object))) p.string_wrapper = false;
        } else if (eq(key, p.spread_key)) p.concat_spreadable = false;
    }
};

fn string(o: *const Object) bool {
    return o.data == .boxed and o.data.boxed.isString();
}

fn typedCtor(o: *const Object) bool {
    return o.data == .native and o.data.native.family == .typed_ctor and o.data.native.data.isNumber();
}

// Most new fields cannot affect these lookups. Existing compact fields
// have already passed this barrier when added. Intrinsic prototypes use
// dictionary storage, including in realms created after engine startup.
pub inline fn property(obj: *const Object, key: Name) void {
    if (key.len == 0) return;
    switch (key[0]) {
        'a' => if (key.len != "apply".len) return,
        'c' => if (key.len != "constructor".len) return,
        'v' => if (key.len != "valueOf".len) return,
        'n' => if (key.len != "next".len) return,
        0xff, '0'...'9' => {},
        else => return,
    }
    changed(obj, key);
}

fn changed(obj: *const Object, key: Name) void {
    const realm = obj.realm orelse return;
    const p = realm.protectors orelse return;
    switch (key[0]) {
        0xff => p.symbol(obj, realm, key),
        'a' => if (eq(key, "apply") and obj.valueOf().is(realm.proto(.function))) {
            p.function_apply = false;
        },
        'c' => if (eq(key, "constructor")) p.constructor(obj, realm),
        'v' => if (string(obj) and eq(key, "valueOf")) {
            p.string_wrapper = false;
        },
        'n' => if (eq(key, "next")) p.iterator(obj, realm, true),
        else => if (p.no_elements and indexedPrototype(obj, realm) and @import("objects.zig").arrayIndex(key) != null) {
            p.no_elements = false;
        },
    }
}

fn indexedPrototype(obj: *const Object, realm: *const rt.Realm) bool {
    const v = obj.valueOf();
    return v.is(realm.proto(.array)) or v.is(realm.proto(.object)) or v.is(realm.proto(.string));
}

pub fn prototype(obj: *const Object, parent: V) void {
    const realm = obj.realm orelse return;
    const p = realm.protectors orelse return;
    if (string(obj) or (parent.isObject() and string(Object.from(parent)))) p.string_wrapper = false;
    if (indexedPrototype(obj, realm)) p.no_elements = false;
    if (typedCtor(obj)) p.typed_species = false;
}
