//! ECMA-402 intrinsics. Constructors and legacy wrappers belong to the
//! creating realm. Bound formatters retain their original receiver.
const std = @import("std");
const rt = @import("vm.zig");
const VM = rt.Engine;
const Error = rt.Error;
const V = @import("value.zig").Value;
const mem = @import("heap.zig");
const Object = mem.Object;
const Name = mem.Name;
const eq = @import("text.zig").eq;
const b = @import("builtins.zig");
const arg = b.arg;
const buf = @import("buffers.zig");
const ops = @import("operations.zig");
const opt = @import("intl_options.zig");
const Kind = opt.Kind;
const State = opt.State;
const locale = @import("intl_locale.zig");
const breaks = @import("intl_break.zig");
fn methods(vm: *VM, obj: V, k: Kind, len: u32, list: []const Name) Error!void {
    try b.initialMethods(vm, obj, .intl, V.int(@backingInt(k)), len, list);
}
fn legacyId(k: Kind) usize {
    return @intFromBool(k == .DateTimeFormat);
}
pub fn install(vm: *VM) Error!void {
    const intl = try vm.object(.object, .ordinary);
    try vm.builtin(vm.globalObject(), "Intl", intl);
    try b.tagObject(vm, intl, "Intl");
    try b.methods(vm, intl, .intl_static, &.{ .{ "getCanonicalLocales", 1 }, .{ "supportedValuesOf", 1 } });
    vm.realm.intl_fallback = try vm.symbol("IntlLegacyConstructedSymbol");
    for (std.meta.tags(Kind)) |k| {
        const name = @tagName(k);
        const proto = try vm.object(if (k == .SegmentIterator) .iterator else .object, .ordinary);
        vm.setProto(k.proto(), proto);
        const id = V.int(@backingInt(k));
        if (k == .Segments) {
            try methods(vm, proto, k, 1, &.{"containing"});
            try b.symbolMethod(vm, proto, .iterator, try b.native(vm, .intl, "[Symbol.iterator]", 0, id));
            continue;
        }
        if (k == .SegmentIterator) {
            try b.tagObject(vm, proto, "Segmenter String Iterator");
            try methods(vm, proto, k, 0, &.{"next"});
            continue;
        }
        const length: u32 = if (k == .Locale) 1 else if (k == .DisplayNames) 2 else 0;
        const ctor = try buf.ctor(vm, proto, .intl_ctor, name, length, id);
        if (k.legacy()) vm.realm.intl_legacy[legacyId(k)] = ctor;
        try b.tagObject(vm, proto, if (k == .v8BreakIterator) "Object" else try std.mem.concat(vm.temp(), u8, &.{ "Intl.", name }));
        try vm.builtin(intl, name, ctor);
        if (k != .Locale) {
            try vm.builtin(ctor, "supportedLocalesOf", try b.native(vm, .intl_static, "supportedLocalesOf", 1, id));
            try methods(vm, proto, k, 0, &.{"resolvedOptions"});
        }
        switch (k) {
            .Locale => {
                try b.initialGetters(vm, proto, .intl, id, &.{ "baseName", "calendar", "caseFirst", "collation", "firstDayOfWeek", "hourCycle", "language", "numberingSystem", "numeric", "region", "script", "variants" });
                try methods(vm, proto, k, 0, &.{ "getCalendars", "getCollations", "getHourCycles", "getNumberingSystems", "getTextInfo", "getTimeZones", "getWeekInfo", "maximize", "minimize", "toString" });
            },
            .Collator => try b.initialGetters(vm, proto, .intl, id, &.{"compare"}),
            .DateTimeFormat, .NumberFormat => {
                try b.initialGetters(vm, proto, .intl, id, &.{"format"});
                try methods(vm, proto, k, 1, &.{"formatToParts"});
                try methods(vm, proto, k, 2, &.{ "formatRange", "formatRangeToParts" });
            },
            .DisplayNames => try methods(vm, proto, k, 1, &.{"of"}),
            .DurationFormat, .ListFormat, .RelativeTimeFormat => try methods(vm, proto, k, if (k == .RelativeTimeFormat) 2 else 1, &.{ "format", "formatToParts" }),
            .PluralRules => {
                try methods(vm, proto, k, 1, &.{"select"});
                try methods(vm, proto, k, 2, &.{"selectRange"});
            },
            .Segmenter => try methods(vm, proto, k, 1, &.{"segment"}),
            .v8BreakIterator => try b.initialGetters(vm, proto, .intl, id, &breaks.keys),
            else => unreachable,
        }
    }
    vm.realm.collator_revision = vm.heap.revision(Object.from(vm.proto(.collator))) orelse 0;
}
pub fn initialize(vm: *VM, k: Kind, locales: V, opts: V) Error!State {
    return initializeFor(vm, k, locales, opts, switch (k) {
        .DateTimeFormat => "Intl.DateTimeFormat",
        .NumberFormat => "Intl.NumberFormat",
        .Collator => "Intl.Collator",
        else => @tagName(k),
    });
}
pub fn prototypeFormatter(vm: *VM, k: Kind, locales: V, opts: V, caller: Name) Error!State {
    if (!opts.is(V.undef)) return initializeFor(vm, k, locales, opts, caller);
    const key: opt.Default = switch (k) {
        .Collator => .collator,
        .NumberFormat => .number,
        else => unreachable,
    };
    if (key.get(vm, locales)) |cached| return cached.*;
    const state = try initializeFor(vm, k, locales, opts, caller);
    try key.save(vm, locales, state);
    return state;
}
fn initializeFor(vm: *VM, k: Kind, locales: V, opts: V, caller: Name) Error!State {
    var s = State{ .kind = k };
    if (k == .Locale) {
        try locale.init(vm, &s, locales, opts);
        return s;
    }
    const list = try opt.canonicalList(vm, locales);
    const o = try opt.options(vm, opts, k == .Collator or k == .DateTimeFormat or k == .NumberFormat or k == .PluralRules or k == .RelativeTimeFormat or k == .v8BreakIterator);
    const usage = if (k == .Collator) try opt.stringFor(vm, o, "usage", &.{ "sort", "search" }, "sort", caller) else "";
    var matched = try opt.resolve(vm, list, o, k);
    matched.caller = caller;
    switch (k) {
        .DateTimeFormat => try @import("intl_date_options.zig").init(vm, &s, &matched, o, .standard, null),
        .DurationFormat => try @import("intl_duration.zig").init(vm, &s, &matched, o),
        .NumberFormat, .PluralRules, .RelativeTimeFormat => try @import("intl_digits.zig").init(vm, &s, &matched, o),
        .Collator => try @import("intl_collator.zig").init(vm, &s, &matched, o, usage),
        .Segmenter => try @import("intl_segment.zig").init(vm, &s, o),
        .v8BreakIterator => try breaks.init(vm, &s, o),
        .DisplayNames, .ListFormat => try @import("intl_list.zig").init(vm, &s, o),
        else => {},
    }
    try matched.apply(vm, &s);
    if (k == .Collator) @import("intl_collator.zig").prepare(&s);
    return s;
}
fn construct(vm: *VM, k: Kind, callee: V, this: V, args: []const V, target: V) Error!V {
    if (target.is(V.undef) and !k.legacy() and k != .Collator and k != .v8BreakIterator) return vm.typeError("Intl constructor requires new");
    const proto = if (target.is(V.undef)) vm.proto(k.proto()) else try vm.prototypeFrom(target, k.proto());
    const s = try initialize(vm, k, arg(args, 0), arg(args, 1));
    const value = try vm.heap.object(proto, .{ .intl = s });
    if (target.is(V.undef) and k.legacy() and try ops.ordinaryInstanceOf(vm, this, callee)) {
        const sym = vm.realm.intl_fallback;
        var desc = mem.Descriptor.constant(value);
        desc.symbol = sym;
        _ = try @import("objects.zig").define(vm, this, sym.bytes(), desc, true);
        return this;
    }
    return value;
}
fn method(vm: *VM, s: *State, name: Name, args: []const V) Error!V {
    return switch (s.kind) {
        .DateTimeFormat => @import("intl_datetime.zig").invoke(vm, s, name, args),
        .DurationFormat => @import("intl_duration.zig").invoke(vm, s, arg(args, 0), eq(name, "formatToParts")),
        .NumberFormat, .PluralRules, .RelativeTimeFormat => @import("intl_number.zig").invoke(vm, s, name, args),
        .Collator => @import("intl_collator.zig").compare(vm, s, try vm.string(arg(args, 0)), try vm.string(arg(args, 1))),
        .ListFormat => @import("intl_list.zig").list(vm, s, arg(args, 0), eq(name, "formatToParts")),
        .DisplayNames => @import("intl_list.zig").display(vm, s, arg(args, 0)),
        .Locale => locale.invoke(vm, s, name),
        else => vm.typeError("Invalid Intl method"),
    };
}
pub fn invoke(vm: *VM, n: mem.Native, callee: V, this: V, args: []const V, target: V) Error!V {
    const name = n.name;
    if (n.family == .intl_static) {
        if (eq(name, "getCanonicalLocales")) return opt.canonicalNames(vm, arg(args, 0));
        if (eq(name, "supportedValuesOf")) return locale.supported(vm, try vm.string(arg(args, 0)));
        return opt.supported(vm, arg(args, 0), arg(args, 1), @fromBackingInt(@intFromFloat(n.data.asNum())));
    }
    if (n.family == .intl_bound) {
        const obj = Object.from(n.data);
        if (obj.data.intl.kind == .v8BreakIterator) return breaks.invoke(vm, obj, callee, arg(args, 0));
        return method(vm, obj.data.intl, "format", args);
    }
    const k: Kind = @fromBackingInt(@intFromFloat(n.data.asNum()));
    if (n.family == .intl_ctor) return construct(vm, k, callee, this, args, target);
    var receiver = this;
    if (k.legacy() and (eq(name, "resolvedOptions") or eq(name, "get format")) and opt.state(this, k) == null and
        try ops.ordinaryInstanceOf(vm, this, vm.realm.intl_legacy[legacyId(k)]))
        receiver = try vm.get(this, vm.realm.intl_fallback.bytes());
    const s = opt.state(receiver, k) orelse return vm.typeError("Incompatible Intl receiver");
    if (eq(name, "resolvedOptions")) return s.resolved(vm);
    if (eq(name, "get format") or eq(name, "get compare")) {
        if (s.bound.is(V.undef)) s.bound = try b.native(vm, .intl_bound, "", if (k == .Collator) 2 else 1, receiver);
        return s.bound;
    }
    if (k == .v8BreakIterator) return breaks.bound(vm, receiver, name[4..]);
    if (k == .Segmenter or k == .Segments or k == .SegmentIterator) return @import("intl_segment.zig").invoke(vm, receiver, s, name, arg(args, 0));
    return method(vm, s, name, args);
}
