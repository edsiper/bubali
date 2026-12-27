//! Shared ECMA-402 option access, language priority lists and locale data.
const std = @import("std");
const rt = @import("vm.zig");
const VM = rt.Engine;
const Error = rt.Error;
const V = @import("value.zig").Value;
const mem = @import("heap.zig");
const Object = mem.Object;
const Name = mem.Name;
const eq = @import("text.zig").eq;
const ops = @import("operations.zig");
const objects = @import("objects.zig");
const cldr = @import("cldr.zig");
const locale = @import("locale.zig");
const Tag = locale.Tag;
const zone = @import("temporal_zone.zig");

pub const Kind = enum {
    Locale,
    Collator,
    DateTimeFormat,
    DisplayNames,
    DurationFormat,
    ListFormat,
    NumberFormat,
    PluralRules,
    RelativeTimeFormat,
    Segmenter,
    Segments,
    SegmentIterator,
    v8BreakIterator,
    pub fn proto(k: Kind) rt.Proto {
        return switch (k) {
            .Locale => .intl_locale,
            .Collator => .collator,
            .DateTimeFormat => .datetime_format,
            .DisplayNames => .display_names,
            .DurationFormat => .duration_format,
            .ListFormat => .list_format,
            .NumberFormat => .number_format,
            .PluralRules => .plural_rules,
            .RelativeTimeFormat => .relative_format,
            .Segmenter => .segmenter,
            .Segments => .segments,
            .SegmentIterator => .segment_iterator,
            .v8BreakIterator => .break_iterator,
        };
    }
    pub fn legacy(k: Kind) bool {
        return k == .DateTimeFormat or k == .NumberFormat;
    }
};
pub const State = struct {
    kind: Kind,
    locale_id: V = V.undef,
    config: V = V.undef,
    bound: V = V.undef,
    input: V = V.undef,
    extra: V = V.undef,
    data: cldr.Node = .{},
    tz: *const zone.Zone = &zone.utc,
    cursor: usize = 0,
    collator: @import("intl_order.zig").Prepared = .{},
    pub fn get(s: *const State, key: Name) V {
        if (s.config.is(V.undef)) return V.undef;
        return if (Object.from(s.config).props.get(key)) |p| p.value else V.undef;
    }
    pub fn str(s: *const State, key: Name) Name {
        const v = s.get(key);
        return if (v.isString()) v.bytes() else "";
    }
    pub fn number(s: *const State, key: Name, default: usize) usize {
        const v = s.get(key);
        return if (v.isNumber()) @intFromFloat(v.asNum()) else default;
    }
    pub fn set(s: *State, vm: *VM, key: Name, v: V) Error!void {
        if (s.config.is(V.undef)) s.config = try vm.heap.object(V.nil, .ordinary);
        try vm.put(s.config, key, v);
    }
    pub fn put(s: *State, vm: *VM, key: Name, v: Name) Error!void {
        try s.set(vm, key, try vm.str(v));
    }
    pub fn usesRoot(s: *const State, vm: *VM) bool {
        return vm.options.dialect.d8 and s.data.index == cldr.forDialect("und", true).index;
    }
    // Root-only bundles request descriptions from the default language,
    // while retaining the selected numeric and calendar patterns.
    pub fn descriptions(s: *const State, vm: *VM) cldr.Node {
        return if (s.usesRoot(vm)) cldr.forDialect(std.mem.sliceTo(vm.options.locale, '-'), true).fallback(cldr.forDialect("en", true)) else s.data;
    }
    pub fn resolved(s: *const State, vm: *VM) Error!V {
        const out = try vm.object(.object, .ordinary);
        try vm.put(out, "locale", s.locale_id);
        if (!s.config.is(V.undef)) {
            const props = &Object.from(s.config).props;
            for (props.keys(), 0..) |key, i| {
                const v = props.at(i).value;
                if (v.is(V.undef) or key[0] == '_') continue;
                try vm.put(out, key, if (v.isObject() and Object.from(v).data == .array) try vm.array(Object.from(v).items.items) else v);
            }
        }
        return out;
    }
};

/// A prototype call with a primitive tag and no options cannot run locale
/// list getters or option lookups. Keep a default and the last such tag per
/// operation. Constructors always get fresh state and fresh bound functions.
pub const Default = enum {
    collator,
    number,
    date,
    time,
    all,

    pub const Cache = struct {
        const count = std.meta.tags(Default).len;
        defaults: [count]V = @splat(V.undef),
        locales: [count]V = @splat(V.undef),
        explicit: [count]V = @splat(V.undef),

        pub fn trace(cache: *const Cache, heap: *mem.Heap) Error!void {
            try heap.markAll(&cache.defaults);
            try heap.markAll(&cache.locales);
            try heap.markAll(&cache.explicit);
        }
    };

    pub fn get(id: Default, vm: *VM, locales: V) ?*const State {
        const index = @backingInt(id);
        const cache = &vm.realm.intl_cache;
        if (locales.is(V.undef)) {
            const v = cache.defaults[index];
            return if (v.is(V.undef)) null else Object.from(v).data.intl;
        }
        if (!locales.isString()) return null;
        const key = cache.locales[index];
        if (key.is(V.undef) or (!key.is(locales) and !eq(key.bytes(), locales.bytes()))) return null;
        return Object.from(cache.explicit[index]).data.intl;
    }

    pub fn save(id: Default, vm: *VM, locales: V, s: State) Error!void {
        const index = @backingInt(id);
        const cache = &vm.realm.intl_cache;
        if (locales.is(V.undef)) {
            cache.defaults[index] = try vm.heap.object(V.nil, .{ .intl = s });
        } else if (locales.isString() and locales.bytes().len <= 128) {
            // Limit retained tag data even for valid tags with long extensions.
            cache.explicit[index] = try vm.heap.object(V.nil, .{ .intl = s });
            cache.locales[index] = locales;
        }
    }
};
pub fn state(v: V, kind: Kind) ?*State {
    if (!v.isObject() or Object.from(v).data != .intl) return null;
    const s = Object.from(v).data.intl;
    return if (s.kind == kind) s else null;
}

pub fn oneOf(value: Name, allowed: []const Name) bool {
    for (allowed) |item| if (eq(item, value)) return true;
    return false;
}
pub fn options(vm: *VM, v: V, coerce: bool) Error!V {
    if (v.is(V.undef) or v.isObject()) return v;
    if (coerce) return objects.box(vm, v);
    return vm.typeError("Options must be an object");
}
pub fn read(vm: *VM, o: V, key: Name) Error!V {
    if (o.is(V.undef)) return V.undef;
    return vm.get(o, key);
}
pub fn option(vm: *VM, o: V, key: Name, allowed: []const Name, default: ?Name) Error!?Name {
    const raw = try read(vm, o, key);
    if (raw.is(V.undef)) return default;
    const s = try vm.string(raw);
    if (allowed.len != 0 and !oneOf(s, allowed)) return vm.rangeError("Invalid internationalization option");
    return s;
}
pub fn string(vm: *VM, o: V, key: Name, allowed: []const Name, default: Name) Error!Name {
    return (try option(vm, o, key, allowed, default)).?;
}
pub fn unicodeOption(vm: *VM, o: V, key: Name) Error!?Name {
    const s = try option(vm, o, key, &.{}, null) orelse return null;
    if (!locale.unicodeType(s)) return vm.rangeError("Invalid Unicode locale type");
    return s;
}
pub fn boolean(vm: *VM, o: V, key: Name) Error!?bool {
    const raw = try read(vm, o, key);
    if (raw.is(V.undef)) return null;
    return ops.truthy(raw);
}
pub fn numeric(vm: *VM, v: V, lo: usize, hi: usize, default: usize) Error!usize {
    return numericField(vm, v, lo, hi, default, "Numeric option");
}
pub fn numericField(vm: *VM, v: V, lo: usize, hi: usize, default: usize, key: Name) Error!usize {
    if (v.is(V.undef)) return default;
    const n = try vm.number(v);
    if (!std.math.isFinite(n) or n < @as(f64, @floatFromInt(lo)) or n > @as(f64, @floatFromInt(hi))) return vm.rangeError(try std.mem.concat(vm.temp(), u8, &.{ key, " value is out of range." }));
    return @intFromFloat(@floor(n));
}
fn bestFit(vm: *VM, o: V) Error!bool {
    const best = eq(try string(vm, o, "localeMatcher", &.{ "lookup", "best fit" }, "best fit"), "best fit");
    return best and (!vm.options.dialect.d8 or vm.options.intl_best_fit);
}
pub fn stringFor(vm: *VM, o: V, property: Name, allowed: []const Name, default: Name, caller: Name) Error!Name {
    const raw = try read(vm, o, property);
    if (raw.is(V.undef)) return default;
    const value = try vm.string(raw);
    if (allowed.len != 0 and !oneOf(value, allowed)) return vm.rangeError(try std.fmt.allocPrint(vm.temp(), "Value {s} out of range for {s} options property {s}", .{ value, caller, property }));
    return value;
}
pub fn tag(vm: *VM, s: Name) Error!Tag {
    return Tag.parse(vm.temp(), s) catch |err| switch (err) {
        error.InvalidTag => vm.rangeError("Invalid language tag"),
        error.OutOfMemory => error.OutOfMemory,
    };
}
pub fn localeString(vm: *VM, item: V) Error!Name {
    if (state(item, .Locale)) |s| return s.locale_id.bytes();
    if (!item.isString() and !item.isObject()) return vm.typeError("Locale must be a string or an object");
    return vm.string(item);
}
pub fn canonicalList(vm: *VM, locales: V) Error![]const Name {
    if (locales.is(V.undef)) return &.{};
    const a = vm.temp();
    const single = locales.isString() or state(locales, .Locale) != null;
    const list = if (single) locales else try objects.box(vm, locales);
    const len = if (single) 1 else try ops.length(vm, try vm.get(list, "length"));
    var seen: std.StringArrayHashMapUnmanaged(void) = .empty;
    for (0..len) |i| {
        const value = if (single) locales else blk: {
            const key = try objects.indexString(vm, i);
            if (!try objects.has(vm, list, key)) continue;
            break :blk try vm.get(list, key);
        };
        const parsed = try tag(vm, try localeString(vm, value));
        try seen.put(a, try parsed.serialize(a), {});
    }
    return seen.keys();
}
pub fn displayTag(vm: *VM, name: Name) Error!Name {
    if (!vm.options.dialect.d8) return name;
    return (try tag(vm, name)).display(vm.temp(), true);
}
pub fn canonicalNames(vm: *VM, locales: V) Error!V {
    const list = try canonicalList(vm, locales);
    if (!vm.options.dialect.d8) return array(vm, list);
    var unique: std.StringArrayHashMapUnmanaged(void) = .empty;
    for (list) |item| try unique.put(vm.temp(), try displayTag(vm, item), {});
    return array(vm, unique.keys());
}
pub fn array(vm: *VM, strings: []const Name) Error!V {
    const result = try vm.array(&.{});
    for (strings) |s| try Object.from(result).append(&vm.heap, try vm.str(s));
    return result;
}

pub const Match = struct {
    name: Name,
    data: cldr.Node,
    requested: Tag,
    selected: Tag,
    caller: Name = "",
    pub fn string(m: Match, vm: *VM, o: V, property: Name, allowed: []const Name, default: Name) Error!Name {
        return stringFor(vm, o, property, allowed, default, m.caller);
    }
    pub fn key(m: *Match, vm: *VM, id: Name, user: ?Name, valid: bool, default: Name) Error!Name {
        const from_tag = m.requested.get(id);
        var choice = default;
        if (from_tag) |v| if (valid) {
            choice = v;
        };
        if (user) |value| choice = value;
        if (from_tag) |v| if (valid and eq(choice, v)) try m.selected.set(vm.temp(), id, v);
        return choice;
    }
    pub fn apply(m: Match, vm: *VM, s: *State) Error!void {
        s.locale_id = try vm.str(try m.selected.serialize(vm.temp()));
        s.data = m.data;
    }
    pub fn numbering(m: *Match, vm: *VM, user: ?Name) Error!Name {
        const system = cldr.table("numberingSystems");
        const option_value = if (user) |u| try std.ascii.allocLowerString(vm.temp(), u) else "";
        const requested = m.requested.get("nu") orelse "";
        const default = m.data.get("numbers").val("defaultNumberingSystem");
        return m.key(vm, "nu", if (system.get(option_value).get("_digits").exists()) option_value else null, system.get(requested).get("_digits").exists(), if (default.len == 0) "latn" else default);
    }
};

fn dataFor(vm: *VM, id: Name) cldr.Node {
    const node = cldr.forDialect(id, vm.options.dialect.d8);
    if (node.exists()) return node;
    const fallback = cldr.table("defaultContent").val(id);
    return if (fallback.len == 0) .{} else cldr.forDialect(fallback, vm.options.dialect.d8);
}
pub fn lookup(vm: *VM, requested: Tag) Error!?Match {
    var name = try requested.base.formatName(vm.temp());
    while (true) {
        var data = dataFor(vm, name);
        // CLDR stores some regional resources beneath the likely script,
        // e.g. Traditional Chinese in Taiwan and Hong Kong.
        if (!data.exists() and requested.base.region.len != 0 and requested.base.script.len == 0 and requested.base.variants.len == 0 and std.mem.findScalar(u8, name, '-') != null) {
            const max = requested.base.maximize();
            if (max.script.len != 0) data = dataFor(vm, try max.formatName(vm.temp()));
        }
        if (data.exists()) return .{ .name = name, .data = data, .requested = requested, .selected = .{ .base = (try tag(vm, name)).base } };
        const end = std.mem.findScalarLast(u8, name, '-') orelse break;
        name = name[0..end];
    }
    return null;
}
const matching = @import("locale_match.zig");
fn rootBundle(language: Name) bool {
    return cldr.table("shellLanguages").get("root").get(language).exists();
}
fn available(kind: Kind, language: Name) bool {
    const inventory = cldr.table("shellLanguages").get(@tagName(kind));
    return !inventory.exists() or inventory.get(language).exists();
}
fn candidate(vm: *VM, request: Tag, best: bool, distance: *usize, kind: Kind) Error!?Match {
    distance.* = 0;
    if (vm.options.dialect.d8 and !best and !available(kind, request.base.lang)) return null;
    var result = try lookup(vm, request);
    if (vm.options.dialect.d8 and rootBundle(request.base.lang)) {
        if (result) |*m| m.data = cldr.forDialect("und", true);
    }
    if (!best) return result;
    if (result) |exact| {
        const fixed = exact.selected.base;
        if ((request.base.region.len == 0 or eq(fixed.region, request.base.region)) and
            (request.base.script.len == 0 or eq(fixed.script, request.base.script))) return exact;
    }
    const related = try vm.locale_matches.find(vm.storage.allocator(), vm.temp(), request.base) orelse return null;
    distance.* = related.distance;
    return .{ .name = related.name, .data = cldr.forDialect(related.name, vm.options.dialect.d8), .requested = request, .selected = try tag(vm, related.name) };
}
pub fn resolve(vm: *VM, list: []const Name, o: V, kind: Kind) Error!Match {
    const best = try bestFit(vm, o);
    var selected: ?Match = null;
    var score: usize = matching.threshold;
    var penalty: usize = 0;
    for (list) |item| {
        var distance: usize = undefined;
        if (try candidate(vm, try tag(vm, item), best, &distance, kind)) |m| {
            if (penalty + distance < score) {
                selected = m;
                score = penalty + distance;
            }
            penalty += matching.demotion;
            if (penalty >= score) break;
        }
    }
    if (selected) |m| {
        if (vm.options.dialect.d8 and !best and m.requested.incompleteExtension()) return vm.rangeError("Internal error. Icu error.");
        return m;
    }
    const fallback = try tag(vm, vm.options.locale);
    return try lookup(vm, fallback) orelse (try lookup(vm, try tag(vm, "en-US"))).?;
}
pub fn supported(vm: *VM, locales: V, opts: V, kind: Kind) Error!V {
    const list = try canonicalList(vm, locales);
    const best = try bestFit(vm, try options(vm, opts, true));
    var distance: usize = undefined;
    const result = try vm.array(&.{});
    for (list) |item| if (try candidate(vm, try tag(vm, item), best, &distance, kind) != null) try Object.from(result).append(&vm.heap, try vm.str(try displayTag(vm, item)));
    return result;
}
